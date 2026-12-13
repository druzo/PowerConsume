#!/usr/bin/env python3
import csv
import glob
import importlib.util
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SCRIPT_PATH = os.path.join(REPO_ROOT, "power_consume.sh")


def extract_embedded_block(start_marker, end_marker):
    with open(SCRIPT_PATH, "r", encoding="utf-8") as f:
        content = f.read()
    pattern = re.escape(start_marker) + r"\n(.*?)\n" + re.escape(end_marker)
    m = re.search(pattern, content, re.DOTALL)
    if not m:
        raise RuntimeError(f"Bloco {start_marker}..{end_marker} não encontrado em power_consume.sh")
    return m.group(1)


class TestPowerConsumeCLI(unittest.TestCase):
    def test_help_flag(self):
        res = subprocess.run([SCRIPT_PATH, "--help"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(res.returncode, 0)
        self.assertIn("--graph", res.stdout)
        self.assertIn("--real-time-graph", res.stdout)
        self.assertIn("--rich-output", res.stdout)
        self.assertIn("--interval", res.stdout)
        self.assertIn("--output-dir", res.stdout)

    def test_missing_minutes_fails(self):
        res = subprocess.run([SCRIPT_PATH], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(res.returncode, 0)

    def test_invalid_minutes_fails(self):
        for bad in ("0", "-5", "abc"):
            res = subprocess.run([SCRIPT_PATH, bad], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.assertNotEqual(res.returncode, 0, f"Deveria falhar para minutos='{bad}'")

    def test_invalid_interval_fails(self):
        res = subprocess.run([SCRIPT_PATH, "1", "-i", "0.05"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(res.returncode, 0)


class TestCHelperAndCalculations(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.mkdtemp(prefix="pc_unit_")
        py_code = extract_embedded_block("cat > \"$py_script\" <<'PYEOF'", "PYEOF")
        py_path = os.path.join(self.tmp_dir, "power_engine.py")
        with open(py_path, "w", encoding="utf-8") as f:
            f.write(py_code)
        spec = importlib.util.spec_from_file_location("power_engine", py_path)
        self.engine = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.engine)

    def tearDown(self):
        shutil.rmtree(self.tmp_dir, ignore_errors=True)

    def test_c_helper_compiles_and_outputs_valid_json(self):
        if shutil.which("gcc") is None:
            self.skipTest("gcc não disponível no ambiente")
        c_code = extract_embedded_block("cat > \"$c_src\" <<'CEOF'", "CEOF")
        c_src = os.path.join(self.tmp_dir, "sys_sampler.c")
        c_bin = os.path.join(self.tmp_dir, "sys_sampler")
        with open(c_src, "w", encoding="utf-8") as f:
            f.write(c_code)
        comp = subprocess.run(["gcc", "-O2", "-Wall", "-Wextra", c_src, "-o", c_bin],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(comp.returncode, 0, f"Erro de compilação C: {comp.stderr}")

        run = subprocess.run([c_bin], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(run.returncode, 0)
        data = json.loads(run.stdout)
        for key in ("ts", "rapl", "cpu_stat", "cpufreq", "hwmon"):
            self.assertIn(key, data)
        self.assertIsInstance(data["ts"], float)
        self.assertIsInstance(data["rapl"], list)
        self.assertIsInstance(data["hwmon"], list)

    def test_python_fallback_sampler_schema(self):
        sample = self.engine.py_sample_sys()
        for key in ("ts", "rapl", "cpu_stat", "cpufreq", "hwmon"):
            self.assertIn(key, sample)
        self.assertGreater(sample["ts"], 0.0)

    def test_line_chart_rendering(self):
        series = [(1.0, 100.0), (2.0, 150.0), (3.0, 120.0), (4.0, 200.0), (5.0, 140.0)]
        chart = self.engine.render_line_chart(series, width=30, height=10)
        self.assertIn("Gráfico de Potência Total (W) x Tempo", chart)
        self.assertIn("Mín: 100.00 W", chart)
        self.assertIn("Pico: 200.00 W", chart)
        self.assertIn("●", chart)

    def test_rapl_wraparound_math(self):
        # Simula wraparound de contador RAPL: max_uj = 1_000_000, prev = 900_000, cur = 100_000 em dt = 1.0s
        # Delta esperado = 200_000 uJ = 0.2 J => 0.2 W
        max_uj = 1_000_000
        prev_e = 900_000
        cur_e = 100_000
        dt = 1.0
        de = cur_e - prev_e
        if de < 0:
            de += max_uj
        watts = (de / 1e6) / dt
        self.assertAlmostEqual(watts, 0.2, places=6)

    def test_compute_snapshot_rows_accuracy(self):
        stats = {
            "CPU Package": {"samples": [40.0, 60.0], "energy_j": 100.0, "peak": 60.0, "source": "Real"},
            "CPU Cores": {"samples": [30.0, 45.0], "energy_j": 75.0, "peak": 45.0, "source": "Estimado"},
            "GPU (NVIDIA)": {"samples": [50.0, 50.0], "energy_j": 100.0, "peak": 50.0, "source": "Real"},
            "RAM": {"samples": [10.0, 10.0], "energy_j": 20.0, "peak": 10.0, "source": "Estimado"},
        }
        rows, t_avg, t_peak, t_j, real_pct = self.engine.compute_snapshot_rows(stats, elapsed_s=2.0, sample_idx=2)
        self.assertAlmostEqual(t_j, 220.0, places=4)
        self.assertAlmostEqual(t_avg, 110.0, places=4)
        self.assertAlmostEqual(t_peak, 120.0, places=4)
        self.assertAlmostEqual(real_pct, (200.0 / 220.0) * 100.0, places=2)
        self.assertEqual(len(rows), 4)

    def test_auto_column_widths_fills_available_width_without_truncation(self):
        cols = ("comp", "cur", "avg", "peak", "wh", "pct", "src")
        headers = {
            "comp": "Componente",
            "cur": "Atual (W)",
            "avg": "Média (W)",
            "peak": "Pico (W)",
            "wh": "Energia (Wh)",
            "pct": "% Total",
            "src": "Medição",
        }
        rows = [
            ("CPU Package (AMD Ryzen 9 7950X)", "65.20", "55.10", "88.40", "0.1234", "45.0%", "Real"),
            ("GPU (NVIDIA RTX 4090)", "120.00", "100.00", "150.00", "0.2500", "55.0%", "Real"),
        ]
        # Simula medição em pixels (8px por caractere)
        measure_fn = lambda text, is_hdr: len(text) * (9 if is_hdr else 8)
        avail_w = 1200
        widths = self.engine.compute_auto_column_widths(cols, headers, rows, measure_fn, avail_w, padding=20)
        self.assertEqual(sum(widths.values()), avail_w)
        for idx, cid in enumerate(cols):
            needed = max(measure_fn(headers[cid], True), *(measure_fn(r[idx], False) for r in rows)) + 20
            self.assertGreaterEqual(widths[cid], needed)

    def test_auto_column_widths_recalculates_on_data_update_and_narrow_window(self):
        cols = ("comp", "cur")
        headers = {"comp": "Componente", "cur": "Atual (W)"}
        measure_fn = lambda text, is_hdr: len(text) * 8
        short_rows = [("CPU", "10.0")]
        long_rows = [("Placa-mãe / Chipset / VRM Integrado Muito Longo", "10.0")]
        w_short = self.engine.compute_auto_column_widths(cols, headers, short_rows, measure_fn, 600, padding=16)
        w_long = self.engine.compute_auto_column_widths(cols, headers, long_rows, measure_fn, 600, padding=16)
        self.assertGreater(w_long["comp"], w_short["comp"])
        # Janela estreita reduz coluna para caber na largura disponível e habilitar word wrap sem truncamento
        w_narrow = self.engine.compute_auto_column_widths(cols, headers, long_rows, measure_fn, 240, padding=16)
        self.assertEqual(sum(w_narrow.values()), 240)
        self.assertGreaterEqual(w_narrow["comp"], 48)

    def test_dynamic_row_height_grows_with_wrapped_content(self):
        cols = ("comp", "cur")
        col_widths = {"comp": 140, "cur": 100}
        measure_cell = lambda text: len(text) * 8
        short_row = ("CPU", "10.00")
        long_row = ("Placa-mãe / Chipset / Controladora VRM Integrada", "10.00")
        h_short = self.engine.compute_row_height_px(short_row, cols, col_widths, measure_cell, line_height_px=18, cell_pad_x=16, cell_pad_y=12)
        h_long = self.engine.compute_row_height_px(long_row, cols, col_widths, measure_cell, line_height_px=18, cell_pad_x=16, cell_pad_y=12)
        self.assertEqual(h_short, 18 + 12)
        self.assertGreater(h_long, h_short)
        lines = self.engine.compute_wrapped_line_count(long_row[0], col_widths["comp"] - 16, measure_cell)
        self.assertEqual(h_long, lines * 18 + 12)


class TestEndToEndReports(unittest.TestCase):
    def setUp(self):
        self.out_dir = tempfile.mkdtemp(prefix="pc_e2e_")

    def tearDown(self):
        shutil.rmtree(self.out_dir, ignore_errors=True)

    def test_short_run_generates_consistent_reports_and_graph(self):
        # Execução de 0.05 min (3 segundos) com intervalo de 0.5s (~6 amostras)
        res = subprocess.run(
            [SCRIPT_PATH, "0.05", "-i", "0.5", "-g", "-q", "-o", self.out_dir],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
        )
        self.assertEqual(res.returncode, 0, f"Falha na execução E2E: {res.stderr}\n{res.stdout}")

        csv_files = glob.glob(os.path.join(self.out_dir, "power_report_*.csv"))
        json_files = glob.glob(os.path.join(self.out_dir, "power_report_*.json"))
        txt_files = glob.glob(os.path.join(self.out_dir, "power_report_*.txt"))
        self.assertEqual(len(csv_files), 1)
        self.assertEqual(len(json_files), 1)
        self.assertEqual(len(txt_files), 1)

        # Valida JSON
        with open(json_files[0], "r", encoding="utf-8") as f:
            jdata = json.load(f)

        self.assertIn("metadata", jdata)
        self.assertIn("summary", jdata)
        self.assertIn("components", jdata)
        self.assertGreaterEqual(jdata["metadata"]["samples"], 3)

        summary = jdata["summary"]
        self.assertGreater(summary["total_avg_w"], 0.0)
        self.assertGreaterEqual(summary["total_peak_w"], summary["total_avg_w"])
        self.assertAlmostEqual(summary["total_energy_wh"], summary["total_energy_j"] / 3600.0, places=4)
        self.assertGreaterEqual(summary["real_telemetry_pct"], 0.0)
        self.assertLessEqual(summary["real_telemetry_pct"], 100.0)

        # Soma dos percentuais principais (excluindo CPU Cores, CPU Uncore e Bateria) deve fechar ~100%
        excluded = {"CPU Cores", "CPU Uncore"}
        main_pct_sum = sum(
            c["pct_total"] for c in jdata["components"]
            if c["component"] not in excluded and not c["component"].startswith("Bateria")
        )
        self.assertAlmostEqual(main_pct_sum, 100.0, delta=0.5)

        # Valida CSV
        with open(csv_files[0], "r", encoding="utf-8") as f:
            rows = list(csv.DictReader(f))
        self.assertGreater(len(rows), 2)
        total_row = next((r for r in rows if r["Componente"] == "TOTAL"), None)
        self.assertIsNotNone(total_row)
        self.assertAlmostEqual(float(total_row["Media_W"]), summary["total_avg_w"], delta=0.05)

        # Valida TXT (tabela, resumo e gráfico)
        with open(txt_files[0], "r", encoding="utf-8") as f:
            txt = f.read()
        self.assertIn("| Componente", txt)
        self.assertIn("| TOTAL", txt)
        self.assertIn("=== Resumo Energético Final ===", txt)
        self.assertIn("=== Gráfico de Potência Total (W) x Tempo ===", txt)

    def test_real_time_graph_flag_streaming(self):
        res = subprocess.run(
            [SCRIPT_PATH, "0.04", "-i", "0.5", "-rtg", "-o", self.out_dir],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
        )
        self.assertEqual(res.returncode, 0, f"Falha com -rtg: {res.stderr}\n{res.stdout}")
        self.assertIn("=== Gráfico de Potência Total (W) x Tempo ===", res.stdout)
        self.assertEqual(len(glob.glob(os.path.join(self.out_dir, "power_report_*.json"))), 1)

    def test_rich_output_headless_with_rtg(self):
        env = os.environ.copy()
        env.pop("DISPLAY", None)
        env.pop("WAYLAND_DISPLAY", None)
        res = subprocess.run(
            [SCRIPT_PATH, "0.04", "-i", "0.5", "-ro", "-rtg", "-q", "-o", self.out_dir],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
            timeout=30,
        )
        self.assertEqual(res.returncode, 0, f"Falha com -ro -rtg headless: {res.stderr}\n{res.stdout}")
        self.assertEqual(len(glob.glob(os.path.join(self.out_dir, "power_report_*.csv"))), 1)
        self.assertEqual(len(glob.glob(os.path.join(self.out_dir, "power_report_*.json"))), 1)
        self.assertEqual(len(glob.glob(os.path.join(self.out_dir, "power_report_*.txt"))), 1)

    def test_rich_output_headless_without_rtg(self):
        env = os.environ.copy()
        env.pop("DISPLAY", None)
        env.pop("WAYLAND_DISPLAY", None)
        res = subprocess.run(
            [SCRIPT_PATH, "0.04", "-i", "0.5", "--rich-output", "-q", "-o", self.out_dir],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
            timeout=30,
        )
        self.assertEqual(res.returncode, 0, f"Falha com --rich-output headless: {res.stderr}\n{res.stdout}")
        self.assertEqual(len(glob.glob(os.path.join(self.out_dir, "power_report_*.csv"))), 1)
        self.assertEqual(len(glob.glob(os.path.join(self.out_dir, "power_report_*.json"))), 1)
        self.assertEqual(len(glob.glob(os.path.join(self.out_dir, "power_report_*.txt"))), 1)


if __name__ == "__main__":
    unittest.main()
