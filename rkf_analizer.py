import os
import sys
from pathlib import Path
import tkinter as tk
from tkinter import filedialog, scrolledtext, ttk, messagebox

import numpy as np
import pandas as pd
from scm.plams import KFFile


# =============================================================================
# Console redirection
# =============================================================================

class ConsoleRedirector:
    """Redirects console output to a Tkinter Text widget."""

    def __init__(self, text_widget):
        self.text_widget = text_widget

    def write(self, text):
        self.text_widget.insert(tk.END, text)
        self.text_widget.see(tk.END)
        self.text_widget.update()

    def flush(self):
        pass


# =============================================================================
# RKF analyzer
# =============================================================================

class RKFAnalyzer:
    """Reads and processes ADF/BAND RKF files."""

    HARTREE_TO_EV = 27.211386470176983

    def __init__(self, file_path):
        self.file_path = file_path
        self.file_name = os.path.basename(file_path)
        self.file_name_lower = self.file_name.lower()
        self.kf = KFFile(file_path)
        print(f"Opened file: {self.file_name}")

    def analyze(self):
        print("Extracting charge-transfer data...")
        df_atoms, df_regions = self.get_charge_transfer()
        print("Extracting PDOS data...")
        df_pdos_atoms, df_pdos_orbitals = self.get_pdos()
        print("Extracting energy decomposition data...")
        df_energy = self.get_energy_decomposition()
        return {
            "atomic_charges": df_atoms,
            "region_charges": df_regions,
            "pdos_atoms": df_pdos_atoms,
            "pdos_orbitals": df_pdos_orbitals,
            "energy": df_energy,
        }

    def _preferred_program_order(self):
        if "band" in self.file_name_lower:
            return ["BAND", "ADF"]
        if "adf" in self.file_name_lower:
            return ["ADF", "BAND"]
        return ["BAND", "ADF"]

    def _safe_read(self, section, variable):
        try:
            return self.kf.read(section, variable)
        except Exception:
            return None

    def _read_atom_symbols(self):
        symbols = self._safe_read("Molecule", "AtomSymbols")
        if symbols is None:
            raise ValueError("Could not read Molecule/AtomSymbols.")
        if isinstance(symbols, str):
            return symbols.split()
        return list(symbols)

    @staticmethod
    def _as_numeric_series(values):
        return pd.to_numeric(pd.Series(list(values)), errors="coerce")

    @staticmethod
    def _is_valid_dataframe(df):
        return df is not None and isinstance(df, pd.DataFrame) and not df.empty

    # -------------------------------------------------------------------------
    # Charge transfer
    # -------------------------------------------------------------------------

    def get_charge_transfer(self):
        readers = {
            "ADF": self._get_charge_transfer_adf,
            "BAND": self._get_charge_transfer_band,
        }
        for program_name in self._preferred_program_order():
            print(f"Trying {program_name} charge-transfer reader...")
            df_atoms, df_regions = readers[program_name]()
            if self._is_valid_dataframe(df_atoms):
                print(f"{program_name} charge-transfer data extracted successfully.")
                return df_atoms, df_regions
            print(f"{program_name} charge-transfer reader found no usable data.")
        print("Notice: No charge-transfer data found.")
        return pd.DataFrame(), pd.DataFrame()

    @staticmethod
    def _build_atom_table(symbols, region_names, fragment_indices):
        rows = []
        for atom_position, symbol in enumerate(symbols):
            try:
                region_index = int(fragment_indices[atom_position]) - 1
                region_name = region_names[region_index]
            except Exception:
                region_name = "Whole_system"
            rows.append({
                "index": atom_position + 1,
                "symbol": symbol,
                "region": region_name,
            })
        return pd.DataFrame(rows)

    def _read_charge_columns(self, df_atoms, section, charge_keys):
        found_any_charge = False
        for column_name, variable_name in charge_keys.items():
            values = self._safe_read(section, variable_name)
            if values is None:
                print(f"Notice: Missing charge data: {section}/{variable_name}.")
                df_atoms[column_name] = np.nan
                continue
            numeric_values = self._as_numeric_series(values)
            if len(numeric_values) != len(df_atoms):
                print(
                    f"Notice: Ignoring {section}/{variable_name}. "
                    f"Expected {len(df_atoms)} values, got {len(numeric_values)}."
                )
                df_atoms[column_name] = np.nan
                continue
            df_atoms[column_name] = numeric_values
            found_any_charge = found_any_charge or df_atoms[column_name].notna().any()
        return df_atoms, found_any_charge

    @staticmethod
    def _sum_regions(df_atoms, charge_columns):
        valid_columns = [
            col for col in charge_columns
            if col in df_atoms.columns
            and pd.api.types.is_numeric_dtype(df_atoms[col])
            and df_atoms[col].notna().any()
        ]
        if not valid_columns:
            return df_atoms[["region"]].drop_duplicates().reset_index(drop=True)
        return df_atoms.groupby("region", as_index=False)[valid_columns].sum()

    def _get_charge_transfer_adf(self):
        try:
            symbols = self._read_atom_symbols()
        except Exception as error:
            print(f"Error: Could not read ADF atom symbols. Details: {error}")
            return None, None

        region_names, fragment_indices, has_regions = self._read_adf_regions(len(symbols))
        df_atoms = self._build_atom_table(symbols, region_names, fragment_indices)
        charge_keys = {
            "CM5": "AtomCharge CM5",
            "Voronoi": "AtomCharge_SCF Voronoi",
            "Mulliken": "AtomCharge Mulliken",
        }
        df_atoms, found_charges = self._read_charge_columns(
            df_atoms, "Properties", charge_keys
        )
        if not found_charges:
            print("Notice: No ADF atomic charges found.")
            return None, None

        df_regions = self._sum_regions(df_atoms, charge_keys.keys())
        df_regions = self._add_adf_region_charge_columns(
            df_regions, region_names, has_regions
        )
        return df_atoms, df_regions

    def _read_adf_regions(self, num_atoms):
        region_names = self._safe_read("Geometry", "fragmenttype")
        fragment_indices = self._safe_read("Geometry", "fragment and atomtype index")
        if region_names is None or fragment_indices is None:
            print("Notice: No ADF region data found. Using Whole_system.")
            return ["Whole_system"], [1] * num_atoms, False
        try:
            if isinstance(region_names, str):
                region_names = region_names.split()
            else:
                region_names = list(region_names)
            return region_names, list(fragment_indices[:num_atoms]), True
        except Exception:
            print("Notice: Invalid ADF region data. Using Whole_system.")
            return ["Whole_system"], [1] * num_atoms, False

    def _add_adf_region_charge_columns(self, df_regions, region_names, has_regions):
        if not has_regions:
            df_regions["Hirshfeld_fragment"] = np.nan
            return df_regions

        values = self._safe_read("Properties", "FragmentCharge Hirshfeld")
        if values is None:
            print("Notice: Missing ADF region charge data: Properties/FragmentCharge Hirshfeld.")
            df_regions["Hirshfeld_fragment"] = np.nan
            return df_regions
        try:
            region_values = pd.DataFrame({
                "region": region_names,
                "Hirshfeld_fragment": list(values),
            })
            return df_regions.merge(region_values, on="region", how="left")
        except Exception:
            df_regions["Hirshfeld_fragment"] = np.nan
            return df_regions

    def _get_charge_transfer_band(self):
        try:
            symbols = self._read_atom_symbols()
        except Exception as error:
            print(f"Error: Could not read BAND atom symbols. Details: {error}")
            return None, None

        region_names, fragment_indices = self._read_band_regions(len(symbols))
        df_atoms = self._build_atom_table(symbols, region_names, fragment_indices)
        charge_keys = {
            "CM5": "CM5",
            "Voronoi": "VDD Charges",
            "Mulliken": "Mulliken Charges",
            "Hirshfeld": "Hirshfeld Charges",
        }
        df_atoms, found_charges = self._read_charge_columns(
            df_atoms, "Scalar Atomic Properties", charge_keys
        )
        if not found_charges:
            print("Notice: No BAND atomic charges found.")
            return None, None
        return df_atoms, self._sum_regions(df_atoms, charge_keys.keys())

    def _read_band_regions(self, num_atoms):
        n_regions = self._safe_read("fragment", "nfrag")
        raw_indices = self._safe_read("fragment", "ifrgat")
        if n_regions is None or raw_indices is None:
            print("Notice: No BAND region data found. Using Whole_system.")
            return ["Whole_system"], [1] * num_atoms
        try:
            n_regions = int(n_regions)
            raw_indices = list(raw_indices)
            region_names = [f"Region_{i + 1}" for i in range(n_regions)]
            fragment_indices = [0] * num_atoms
            for region_idx in range(n_regions):
                chunk = raw_indices[region_idx * num_atoms:(region_idx + 1) * num_atoms]
                for atom_id in chunk:
                    atom_id = int(atom_id)
                    if 1 <= atom_id <= num_atoms:
                        fragment_indices[atom_id - 1] = region_idx + 1
            fragment_indices = [idx or 1 for idx in fragment_indices]
            return region_names, fragment_indices
        except Exception:
            print("Notice: Invalid BAND region data. Using Whole_system.")
            return ["Whole_system"], [1] * num_atoms

    # -------------------------------------------------------------------------
    # Energy decomposition
    # -------------------------------------------------------------------------

    def get_energy_decomposition(self):
        readers = {
            "ADF": self._get_energy_decomposition_adf,
            "BAND": self._get_energy_decomposition_band,
        }
        for program_name in self._preferred_program_order():
            print(f"Trying {program_name} energy decomposition reader...")
            df = readers[program_name]()
            if self._is_valid_dataframe(df):
                print(f"{program_name} energy decomposition extracted successfully.")
                return df
            print(f"{program_name} energy decomposition reader found no usable data.")
        print("Notice: No energy decomposition data found.")
        return pd.DataFrame()

    def _get_energy_decomposition_adf(self):
        keys = [
            "Electrostatic Energy",
            "Kinetic Energy",
            "XC Energy",
            "Bond Energy",
        ]
        data = {}
        try:
            for key in keys:
                data[key] = [self.kf.read("Energy", key) * self.HARTREE_TO_EV]
            data["Coulomb (Steric+OrbInt) Energy"] = [
                data["Bond Energy"][0]
                - data["Electrostatic Energy"][0]
                - data["Kinetic Energy"][0]
                - data["XC Energy"][0]
            ]
            columns = [
                "Electrostatic Energy",
                "Kinetic Energy",
                "XC Energy",
                "Coulomb (Steric+OrbInt) Energy",
                "Bond Energy",
            ]
            return pd.DataFrame(data)[columns]
        except Exception:
            return None

    def _get_energy_decomposition_band(self):
        keys = [
            "Electrostatic",
            "Kinetic energy",
            "XC",
            "Madelung",
            "Dispersion",
            "V(def)*rho(def)",
            "V(atomic)*rho(def)",
            #"V(def)*err", #this variable isnt sum to total energy
        ]
        data = {}
        try:
            for key in keys:
                data[key] = [self.kf.read("Bond energy terms", key) * self.HARTREE_TO_EV]
            data["Total"] = [sum(values[0] for values in data.values())]
            return pd.DataFrame(data)
        except Exception:
            return None

    # -------------------------------------------------------------------------
    # PDOS
    # -------------------------------------------------------------------------

    def get_pdos(self):
        try:
            atom_symbols = self._read_pdos_atom_symbols()
            atom_mapping_old = self.kf.read("geometry", "Atom map old order")
            atom_mapping_new = self.kf.read("geometry", "Atom map new order")
            energies = np.array(self.kf.read("DOS", "Energies")) * self.HARTREE_TO_EV
            pdos_raw = np.array(self.kf.read("DOS", "DOS per basis function")) / self.HARTREE_TO_EV
            n_energies = int(self.kf.read("DOS", "nEnergies"))
            atom_index = np.array(self.kf.read("DOS", "Atom per basis function"))
            total_dos = np.array(self.kf.read("DOS", "Total DOS")) / self.HARTREE_TO_EV
            m_values = self.kf.read("DOS", "M-value per basis function")
            l_values = self.kf.read("DOS", "L-value per basis function")

            df_basis = self._build_pdos_basis_table(pdos_raw, atom_index, n_energies)
            df_atoms = self._build_pdos_atom_table(
                energies, df_basis, atom_symbols, atom_mapping_new, total_dos
            )
            df_orbitals = self._build_pdos_orbital_table(
                energies, df_basis, atom_index, atom_symbols,
                atom_mapping_old, m_values, l_values
            )
            print("PDOS data extracted successfully.")
            return df_atoms, df_orbitals
        except Exception as error:
            print(f"Notice: Could not process PDOS data. Details: {error}")
            return pd.DataFrame(), pd.DataFrame()

    def _read_pdos_atom_symbols(self):
        raw = self.kf.read("Molecule", "AtomSymbols")
        if isinstance(raw, str):
            return raw.split()
        if isinstance(raw, np.ndarray) and raw.ndim == 2:
            return list(np.diag(raw))
        return list(raw)

    @staticmethod
    def _build_pdos_basis_table(pdos_raw, atom_index, n_energies):
        matrix = pdos_raw.reshape(len(atom_index), n_energies).T
        return pd.DataFrame(matrix, columns=atom_index)

    @staticmethod
    def _build_pdos_atom_table(energies, df_basis, atom_symbols, atom_mapping_new, total_dos):
        # transpose+groupby avoids the deprecated groupby(..., axis=1)
        df_summed = df_basis.T.groupby(level=0).sum().T
        columns = [("Indexes", "Symbol")]
        data = [energies]
        for atom_idx in sorted(df_summed.columns):
            symbol = atom_symbols[int(atom_idx) - 1]
            mapped_idx = int(atom_mapping_new[int(atom_idx) - 1])
            columns.append((atom_idx, symbol))
            data.append(df_summed[mapped_idx].values)
        columns.append(("Total_DOS", "Symbol"))
        data.append(total_dos)
        return pd.DataFrame(np.array(data).T, columns=pd.MultiIndex.from_tuples(columns))

    @staticmethod
    def _build_pdos_orbital_table(
        energies, df_basis, atom_index, atom_symbols,
        atom_mapping_old, m_values, l_values
    ):
        rows = []
        for pos in range(len(atom_index)):
            atom_idx = int(atom_index[pos])
            mapped_idx = int(atom_mapping_old[atom_idx - 1])
            rows.append((
                mapped_idx,
                atom_symbols[mapped_idx - 1],
                int(m_values[pos]),
                int(l_values[pos]),
                df_basis.iloc[:, pos].values,
            ))
        rows.sort(key=lambda x: (x[0], x[2], x[3]))
        columns = [("Indexes", "Symbol", "M_number", "L_number")]
        data = [energies]
        for atom_idx, symbol, m_value, l_value, values in rows:
            columns.append((atom_idx, symbol, m_value, l_value))
            data.append(values)
        return pd.DataFrame(np.array(data).T, columns=pd.MultiIndex.from_tuples(columns))


# =============================================================================
# CSV writer - five plain CSV files in one result folder
# =============================================================================

class CSVResultWriter:
    FILE_PREFIXES = {
        "energy": "energy_",
        "atomic_charges": "charge_",
        "region_charges": "sumcharge_",
        "pdos_atoms": "atomdos_",
        "pdos_orbitals": "orbitaldos_",
    }

    def __init__(self, output_folder):
        self.output_folder = output_folder

    @staticmethod
    def _is_empty(df):
        return df is None or not isinstance(df, pd.DataFrame) or df.empty

    @staticmethod
    def _default_base_name(original_path):
        parent_name = os.path.basename(os.path.dirname(original_path))
        base_name = parent_name.replace(".results", "")
        if not base_name:
            base_name = Path(original_path).stem
        return base_name

    @staticmethod
    def _format_float(value):
        """Formats only CSV output; source DataFrames keep full precision."""
        if pd.isna(value):
            return ""
        value = float(value)
        if value == 0.0:
            return "0"
        if abs(value) >= 1.0:
            return f"{value:.2f}"
        decimal_places = max(0, 3 - int(np.floor(np.log10(abs(value)))) - 1)
        return f"{value:.{decimal_places}f}"

    def _write_dataframe(self, df, path):
        df.to_csv(
            path,
            index=False,
            lineterminator="\n",
            float_format=self._format_float,
        )

    def save_with_dialog(self, results, original_path):
        if all(self._is_empty(df) for df in results.values()):
            print("Aborting save: no valid data found.")
            return None
        base_name = self._default_base_name(original_path)
        parent_folder = filedialog.askdirectory(
            title="Select parent folder for the result folder",
            initialdir=self.output_folder,
        )
        if not parent_folder:
            print("Saving cancelled by user.")
            return None
        result_folder = self._unique_folder(os.path.join(parent_folder, base_name))
        return self.save(results, result_folder, base_name)

    @staticmethod
    def _unique_folder(folder_path):
        candidate = folder_path
        counter = 2
        while os.path.exists(candidate):
            candidate = f"{folder_path}_{counter}"
            counter += 1
        return candidate

    def save(self, results, result_folder, base_name=None):
        try:
            os.makedirs(result_folder, exist_ok=True)
            if base_name is None:
                base_name = os.path.basename(result_folder)
            print(f"Saving results to folder: {result_folder}")
            saved = 0
            for key, prefix in self.FILE_PREFIXES.items():
                df = results.get(key)
                if self._is_empty(df):
                    print(f"Notice: {key} is empty; file not created.")
                    continue
                path = os.path.join(result_folder, f"{prefix}{base_name}.csv")
                self._write_dataframe(df, path)
                print(f"Saved: {os.path.basename(path)}")
                saved += 1
            print(f"Successfully saved {saved} CSV file(s).")
            return result_folder
        except Exception as error:
            print(f"Error while saving CSV files. Details: {error}")
            return None


# =============================================================================
# Folder aggregation
# =============================================================================

class CSVResultAggregator:
    FILE_PREFIXES = CSVResultWriter.FILE_PREFIXES

    def __init__(self, output_folder, parent_window):
        self.output_folder = output_folder
        self.parent_window = parent_window

    def _choose_multiple_simulation_folders(self, initialdir):
        """
        Select one parent folder and recursively find all folders containing
        charge_*.csv result files.
        """
        parent_folder = filedialog.askdirectory(
            title="Select parent folder containing simulation result folders",
            initialdir=initialdir,
            parent=self.parent_window,
        )

        if not parent_folder:
            return []

        parent_path = Path(parent_folder)
        candidates = []

        print(f"Searching for simulation results in: {parent_path}")

        # Check the selected folder and all its subfolders.
        folders_to_check = [parent_path]

        folders_to_check.extend(
            path
            for path in parent_path.rglob("*")
            if path.is_dir()
        )

        for folder in folders_to_check:
            try:
                files_in_folder = [
                    path
                    for path in folder.iterdir()
                    if path.is_file()
                ]
            except (PermissionError, OSError) as error:
                print(f"Notice: Could not access folder: {folder}")
                print(f"Details: {error}")
                continue

            charge_files = [
                path
                for path in files_in_folder
                if path.name.lower().startswith("charge_")
                and path.suffix.lower() == ".csv"
            ]

            if charge_files:
                candidates.append(str(folder))
                print(
                    f"Found result folder: {folder} "
                    f"({len(charge_files)} charge file(s))"
                )

        # Remove duplicates while preserving order.
        candidates = list(dict.fromkeys(candidates))

        if not candidates:
            print("No folders containing charge_*.csv were found.")

            # Diagnostic information.
            example_csv_files = list(parent_path.rglob("*.csv"))
            example_csv_files.extend(parent_path.rglob("*.CSV"))
            example_csv_files = list(dict.fromkeys(example_csv_files))

            if example_csv_files:
                print("CSV files found, but none matched charge_*.csv:")
                for path in example_csv_files[:20]:
                    print(f"  - {path}")

                if len(example_csv_files) > 20:
                    print(
                        f"  ... and {len(example_csv_files) - 20} more CSV files."
                    )
            else:
                print("No CSV files were found in the selected folder tree.")

            messagebox.showwarning(
                "No result folders found",
                (
                    "No folders containing charge_*.csv were found.\n\n"
                    "Check the console output for the detected CSV file names."
                ),
                parent=self.parent_window,
            )
            return []

        selected_folders = []

        window = tk.Toplevel(self.parent_window)
        window.title("Select simulation result folders")
        window.geometry("850x520")
        window.transient(self.parent_window)
        window.grab_set()

        ttk.Label(
            window,
            text=(
                "Select one or more adsorption simulation folders.\n"
                "Use Ctrl or Shift to select multiple folders."
            ),
            padding=12,
        ).pack(anchor=tk.W)

        list_frame = ttk.Frame(window)
        list_frame.pack(
            fill=tk.BOTH,
            expand=True,
            padx=12,
            pady=(0, 10),
        )

        scrollbar = ttk.Scrollbar(
            list_frame,
            orient=tk.VERTICAL,
        )
        scrollbar.pack(side=tk.RIGHT, fill=tk.Y)

        listbox = tk.Listbox(
            list_frame,
            height=18,
            selectmode=tk.EXTENDED,
            exportselection=False,
            yscrollcommand=scrollbar.set,
        )
        listbox.pack(
            side=tk.LEFT,
            fill=tk.BOTH,
            expand=True,
        )

        scrollbar.configure(command=listbox.yview)

        for folder in candidates:
            listbox.insert(tk.END, folder)

        # Select all found folders by default.
        listbox.selection_set(0, tk.END)

        def select_all():
            listbox.selection_set(0, tk.END)

        def clear_selection():
            listbox.selection_clear(0, tk.END)

        def finish():
            selected_folders.extend(
                candidates[index]
                for index in listbox.curselection()
            )
            window.destroy()

        def cancel():
            selected_folders.clear()
            window.destroy()

        controls = ttk.Frame(window, padding=12)
        controls.pack(fill=tk.X)

        ttk.Button(
            controls,
            text="Select all",
            command=select_all,
        ).pack(side=tk.LEFT)

        ttk.Button(
            controls,
            text="Clear selection",
            command=clear_selection,
        ).pack(side=tk.LEFT, padx=8)

        ttk.Button(
            controls,
            text="Cancel",
            command=cancel,
        ).pack(side=tk.RIGHT)

        ttk.Button(
            controls,
            text="Finish selection",
            command=finish,
        ).pack(side=tk.RIGHT, padx=8)

        window.protocol("WM_DELETE_WINDOW", cancel)
        self.parent_window.wait_window(window)

        return selected_folders

    def aggregate_with_dialog(self):
        substrate_folder = filedialog.askdirectory(
            title="Select substrate result folder",
            initialdir=self.output_folder,
        )
        if not substrate_folder:
            print("Aggregation cancelled: no substrate folder selected.")
            return

        molecule_folder = filedialog.askdirectory(
            title="Select adsorbed molecule result folder",
            initialdir=os.path.dirname(substrate_folder),
        )
        if not molecule_folder:
            print("Aggregation cancelled: no molecule folder selected.")
            return

        simulation_folders = self._choose_multiple_simulation_folders(
            os.path.dirname(substrate_folder)
        )
        if not simulation_folders:
            print("Aggregation cancelled: no simulation folders selected.")
            return

        print("\n--- Starting adsorption aggregation ---")
        print(f"Substrate folder: {substrate_folder}")
        print(f"Molecule folder: {molecule_folder}")
        print(f"Simulation folders: {len(simulation_folders)}")

        try:
            result_tables = self.aggregate(
                substrate_folder, molecule_folder, simulation_folders
            )
        except Exception as error:
            print(f"Aggregation failed. Details: {error}")
            return

        parent = filedialog.askdirectory(
            title="Select parent folder for aggregated results",
            initialdir=self.output_folder,
        )
        if not parent:
            print("Saving aggregated results cancelled.")
            return

        output = CSVResultWriter._unique_folder(
            os.path.join(parent, "Aggregated_Results")
        )
        try:
            self._save_aggregation_tables(result_tables, output)
            print(f"Aggregation complete. Saved in: {output}\n")
        except Exception as error:
            print(f"Error while saving aggregated results. Details: {error}")

    @staticmethod
    def _find_prefixed_csv(folder, prefix):
        matches = sorted(Path(folder).glob(f"{prefix}*.csv"))
        if not matches:
            return None
        if len(matches) > 1:
            raise ValueError(
                f"Folder '{folder}' contains more than one '{prefix}*.csv' file."
            )
        return str(matches[0])

    def _read_result_folder(self, folder):
        result = {"folder": folder, "name": os.path.basename(folder)}
        for key, prefix in self.FILE_PREFIXES.items():
            path = self._find_prefixed_csv(folder, prefix)
            if path is None:
                result[key] = pd.DataFrame()
                continue
            header_rows = 2 if key == "pdos_atoms" else 4 if key == "pdos_orbitals" else 1
            result[key] = pd.read_csv(path, header=list(range(header_rows)))
        return result

    @staticmethod
    def _get_atomic_charges(result, source_name):
        df = result["atomic_charges"]
        if df.empty:
            raise ValueError(f"{source_name}: missing charge_*.csv file.")
        if "index" not in df.columns:
            raise ValueError(f"{source_name}: charge file has no 'index' column.")
        return df

    @staticmethod
    def _get_energy_row(result):
        df = result["energy"]
        return pd.Series(dtype=float) if df.empty else df.iloc[0]

    @staticmethod
    def _numeric_columns(df, ignored_columns=None):
        ignored_columns = ignored_columns or set()
        output = []
        for column in df.columns:
            if column in ignored_columns:
                continue
            if pd.to_numeric(df[column], errors="coerce").notna().any():
                output.append(column)
        return output

    def aggregate(self, substrate_folder, molecule_folder, simulation_folders):
        substrate = self._read_result_folder(substrate_folder)
        molecule = self._read_result_folder(molecule_folder)
        substrate_atoms = self._get_atomic_charges(substrate, "substrate")
        molecule_atoms = self._get_atomic_charges(molecule, "molecule")
        n_substrate_atoms = len(substrate_atoms)
        n_molecule_atoms = len(molecule_atoms)

        summaries = []
        atom_frames = []

        for folder in simulation_folders:
            simulation = self._read_result_folder(folder)
            simulation_name = simulation["name"]
            print(f"Processing simulation folder: {simulation_name}")
            simulation_atoms = self._get_atomic_charges(simulation, simulation_name)
            n_simulation_atoms = len(simulation_atoms)
            adsorbate_atom_count = n_simulation_atoms - n_substrate_atoms
            if adsorbate_atom_count <= 0 or adsorbate_atom_count % n_molecule_atoms != 0:
                raise ValueError(f"{simulation_name}: atom count mismatch.")
            n_molecules = adsorbate_atom_count // n_molecule_atoms

            summary = {
                "Simulation_Folder": simulation_name,
                "Substrate_Folder": substrate["name"],
                "Molecule_Folder": molecule["name"],
                "Substrate_Atoms": n_substrate_atoms,
                "Molecule_Atoms": n_molecule_atoms,
                "Molecules_In_Simulation": n_molecules,
                "Simulation_Atoms": n_simulation_atoms,
            }
            summary.update(self._calculate_energy_differences(
                substrate, molecule, simulation, n_molecules
            ))
            summary.update(self._calculate_charge_transfer(
                substrate_atoms, simulation_atoms, n_substrate_atoms
            ))
            summaries.append(summary)

            atom_frames.append(self._calculate_atomic_charge_differences(
                simulation_name, substrate_atoms, molecule_atoms, simulation_atoms,
                n_substrate_atoms, n_molecule_atoms, n_molecules
            ))

        return {
            "adsorption_summary": pd.DataFrame(summaries),
            "atomic_charge_differences": (
                pd.concat(atom_frames, ignore_index=True)
                if atom_frames else pd.DataFrame()
            ),
        }

    def _calculate_energy_differences(self, substrate, molecule, simulation, n_molecules):
        sub = self._get_energy_row(substrate)
        mol = self._get_energy_row(molecule)
        sim = self._get_energy_row(simulation)
        if sub.empty or mol.empty or sim.empty:
            print("Notice: Missing energy data. Energy differences skipped.")
            return {}
        result = {}
        for column in sorted(set(sub.index) & set(mol.index) & set(sim.index)):
            a = pd.to_numeric(sub[column], errors="coerce")
            b = pd.to_numeric(mol[column], errors="coerce")
            c = pd.to_numeric(sim[column], errors="coerce")
            if pd.isna(a) or pd.isna(b) or pd.isna(c):
                continue
            diff = c - a - n_molecules * b
            result[f"{column}_Difference_Total_eV"] = diff
            result[f"{column}_Difference_Per_Molecule_eV"] = diff / n_molecules
        return result

    def _calculate_charge_transfer(self, substrate_atoms, simulation_atoms, n_substrate_atoms):
        ignored = {"index", "symbol", "region"}
        sim_part = simulation_atoms.iloc[:n_substrate_atoms]
        common = set(self._numeric_columns(sim_part, ignored)) & set(
            self._numeric_columns(substrate_atoms, ignored)
        )
        result = {}
        for column in sorted(common):
            sim_sum = pd.to_numeric(sim_part[column], errors="coerce").sum()
            ref_sum = pd.to_numeric(substrate_atoms[column], errors="coerce").sum()
            transfer = sim_sum - ref_sum
            result[f"Charge_Transfer_Substrate_{column}"] = transfer
            result[f"Charge_Transfer_Molecule_{column}"] = -transfer
        return result

    def _calculate_atomic_charge_differences(
        self, simulation_name, substrate_atoms, molecule_atoms, simulation_atoms,
        n_substrate_atoms, n_molecule_atoms, n_molecules
    ):
        """One output row per atom; charge methods are separate column groups."""
        ignored = {"index", "symbol", "region"}
        common = sorted(
            set(self._numeric_columns(simulation_atoms, ignored))
            & set(self._numeric_columns(substrate_atoms, ignored))
            & set(self._numeric_columns(molecule_atoms, ignored))
        )
        rows = []

        def build_row(sim_row, ref_row, group, molecule_number):
            row = {
                "Simulation_Folder": simulation_name,
                "Group": group,
                "Molecule_Number": molecule_number,
                "Simulation_Atom_Index": int(sim_row["index"]),
                "Reference_Atom_Index": int(ref_row["index"]),
                "Simulation_Symbol": sim_row.get("symbol", ""),
                "Reference_Symbol": ref_row.get("symbol", ""),
                "Simulation_Region": sim_row.get("region", ""),
                "Reference_Region": ref_row.get("region", ""),
            }
            for method in common:
                sim_value = pd.to_numeric(sim_row[method], errors="coerce")
                ref_value = pd.to_numeric(ref_row[method], errors="coerce")
                row[f"{method}_Simulation"] = sim_value
                row[f"{method}_Reference"] = ref_value
                row[f"{method}_Difference"] = (
                    sim_value - ref_value
                    if not pd.isna(sim_value) and not pd.isna(ref_value)
                    else np.nan
                )
            return row

        for pos in range(n_substrate_atoms):
            rows.append(build_row(
                simulation_atoms.iloc[pos], substrate_atoms.iloc[pos], "Substrate", 0
            ))

        for molecule_number in range(n_molecules):
            start = n_substrate_atoms + molecule_number * n_molecule_atoms
            for local_pos in range(n_molecule_atoms):
                rows.append(build_row(
                    simulation_atoms.iloc[start + local_pos],
                    molecule_atoms.iloc[local_pos],
                    "Molecule",
                    molecule_number + 1,
                ))
        return pd.DataFrame(rows)

    @staticmethod
    def _save_aggregation_tables(result_tables, output_folder):
        os.makedirs(output_folder, exist_ok=True)
        for name, df in result_tables.items():
            if df is None or df.empty:
                continue
            path = os.path.join(output_folder, f"{name}.csv")
            df.to_csv(
                path,
                index=False,
                lineterminator="\n",
                float_format=CSVResultWriter._format_float,
            )
            print(f"Saved: {os.path.basename(path)}")


# =============================================================================
# GUI application
# =============================================================================

class App(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("ADF/BAND RKF Analyzer")
        self.geometry("880x620")
        self.minsize(820, 560)
        self.configure(bg="#f3f6fb")
        self.output_folder = os.path.join(
            os.path.expanduser("~"), "Desktop", "ADF_Results_Output"
        )
        os.makedirs(self.output_folder, exist_ok=True)
        self.last_input_dir = self.output_folder
        self.writer = CSVResultWriter(self.output_folder)
        self.aggregator = CSVResultAggregator(self.output_folder, self)
        self._configure_style()
        self._build_ui()
        self._redirect_console()
        print("Program initialized. Please select an RKF file or RKF folder.")

    def _configure_style(self):
        style = ttk.Style(self)
        try:
            style.theme_use("clam")
        except Exception:
            pass
        style.configure("Main.TFrame", background="#f3f6fb")
        style.configure(
            "Header.TLabel", background="#f3f6fb", foreground="#1f2937",
            font=("Segoe UI", 18, "bold")
        )
        style.configure(
            "Subheader.TLabel", background="#f3f6fb", foreground="#4b5563",
            font=("Segoe UI", 10)
        )
        style.configure(
            "Section.TLabel", background="#f3f6fb", foreground="#111827",
            font=("Segoe UI", 10, "bold")
        )
        style.configure("Primary.TButton", font=("Segoe UI", 11, "bold"), padding=10)
        style.configure("Secondary.TButton", font=("Segoe UI", 11), padding=10)

    def _build_ui(self):
        main = ttk.Frame(self, style="Main.TFrame", padding=20)
        main.pack(fill=tk.BOTH, expand=True)
        ttk.Label(main, text="ADF/BAND RKF Analyzer", style="Header.TLabel").pack(anchor=tk.W)
        ttk.Label(
            main,
            text="Analyze RKF files, export five CSV files and aggregate energies and charges.",
            style="Subheader.TLabel",
        ).pack(anchor=tk.W, pady=(2, 18))

        buttons = ttk.Frame(main, style="Main.TFrame")
        buttons.pack(fill=tk.X, pady=(0, 16))
        ttk.Button(
            buttons, text="Analyze single RKF file", command=self.process_file,
            style="Primary.TButton"
        ).pack(side=tk.LEFT, fill=tk.X, expand=True, padx=(0, 6))
        ttk.Button(
            buttons, text="Analyze RKF folder", command=self.process_folder,
            style="Primary.TButton"
        ).pack(side=tk.LEFT, fill=tk.X, expand=True, padx=6)
        ttk.Button(
            buttons, text="Aggregate result folders", command=self.aggregate_results,
            style="Secondary.TButton"
        ).pack(side=tk.LEFT, fill=tk.X, expand=True, padx=(6, 0))

        ttk.Label(main, text="Console output", style="Section.TLabel").pack(
            anchor=tk.W, pady=(0, 6)
        )
        console_frame = tk.Frame(
            main, bg="#111827", highlightbackground="#d1d5db", highlightthickness=1
        )
        console_frame.pack(fill=tk.BOTH, expand=True)
        self.console_text = scrolledtext.ScrolledText(
            console_frame, wrap=tk.WORD, height=24, font=("Consolas", 10),
            bg="#111827", fg="#e5e7eb", insertbackground="#e5e7eb",
            relief=tk.FLAT, borderwidth=0
        )
        self.console_text.pack(padx=10, pady=10, fill=tk.BOTH, expand=True)

    def _redirect_console(self):
        sys.stdout = ConsoleRedirector(self.console_text)
        sys.stderr = ConsoleRedirector(self.console_text)

    def _analyze_one_rkf(self, file_path, ask_save=True):
        print(f"\n--- Starting analysis for: {os.path.basename(file_path)} ---")
        results = RKFAnalyzer(file_path).analyze()
        if all(CSVResultWriter._is_empty(df) for df in results.values()):
            print("Skipping save: no valid data found.")
            return

        base_name = self.writer._default_base_name(file_path)
        if ask_save:
            self.writer.save_with_dialog(results, file_path)
        else:
            result_folder = self.writer._unique_folder(
                os.path.join(self.output_folder, base_name)
            )
            self.writer.save(results, result_folder, base_name)
        print("--- Analysis complete ---\n")

    def process_file(self):
        file_path = filedialog.askopenfilename(
            title="Select RKF File", initialdir=self.last_input_dir,
            filetypes=[("RKF Files", "*.rkf"), ("All Files", "*.*")]
        )
        if not file_path:
            print("File selection cancelled.")
            return
        self.last_input_dir = os.path.dirname(file_path)
        try:
            self._analyze_one_rkf(file_path, ask_save=True)
        except Exception as error:
            print(f"Unexpected error during analysis. Details: {error}")

    def process_folder(self):
        folder_path = filedialog.askdirectory(
            title="Select folder with RKF files", initialdir=self.last_input_dir
        )
        if not folder_path:
            print("Folder selection cancelled.")
            return
        self.last_input_dir = folder_path
        rkf_paths = sorted(
            path for path in Path(folder_path).rglob("*")
            if path.is_file() and path.suffix.lower() == ".rkf"
        )
        if not rkf_paths:
            print("No RKF files found in selected folder or subfolders.")
            return

        print("\n--- Starting batch RKF analysis ---")
        print(f"RKF files found: {len(rkf_paths)}")
        success_count = 0
        failed_count = 0
        for path in rkf_paths:
            try:
                self._analyze_one_rkf(str(path), ask_save=False)
                success_count += 1
            except Exception as error:
                failed_count += 1
                print(f"Error while processing {path.name}. Details: {error}")
        print("--- Batch RKF analysis complete ---")
        print(f"Successfully processed: {success_count}")
        print(f"Failed: {failed_count}")
        print(f"Result folders saved in: {self.output_folder}\n")

    def aggregate_results(self):
        self.aggregator.aggregate_with_dialog()


if __name__ == "__main__":
    app = App()
    app.mainloop()
