#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

echo "[1/3] Validando sintaxe Bash (bash -n)..."
bash -n "$SCRIPT_DIR/power_consume.sh"

echo "[2/3] Executando suíte de testes unitários e de integração (Python unittest)..."
python3 -m unittest discover -s "$SCRIPT_DIR/tests" -p "test_*.py" -v

echo "[3/3] Todos os testes concluídos com sucesso."
