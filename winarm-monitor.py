#!/usr/bin/env python3
"""winarm-monitor.py - acompanha a instalacao Oracle WinARM de fora.

Roda no seu PC (Python 3, somente biblioteca padrao). Dado o IP publico
da instancia, faz polling de SSH (22), RDP (3389) e, opcionalmente, de
uma URL de status/beacon. So afirma progresso com EVIDENCIA POSITIVA:
porta que abriu/fechou ou status recebido do beacon. Silencio nao e
progresso: passado o limiar sem evidencia nova, ele manda olhar a
console serial da Oracle.

Uso:
  python3 winarm-monitor.py 144.22.159.189
  python3 winarm-monitor.py 144.22.159.189 --status-url https://exemplo/status --token SEGREDO
  python3 winarm-monitor.py --demo          # simulacao, sem servidor
"""
import argparse
import json
import socket
import sys
import time
import urllib.request
from datetime import datetime

CHECKPOINTS = [
    (5, "reboot confirmado (SSH fechou ou beacon do estagio)"),
    (15, "WinPE/Setup rodando (beacon fase=winpe/setup ou SSH fechado)"),
    (40, "RDP respondendo (porta 3389 aberta)"),
]


def now_str():
    return datetime.now().strftime("%H:%M:%S")


def fmt_elapsed(sec):
    m, s = divmod(int(sec), 60)
    return f"{m:02d}:{s:02d}"


def port_open(host, port, timeout=3.0):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def fetch_status(url, token):
    """Retorna dict de status ou None. Nunca levanta excecao."""
    try:
        sep = "&" if "?" in url else "?"
        full = url + (f"{sep}token={token}" if token else "")
        req = urllib.request.Request(full, headers={"User-Agent": "winarm-monitor/0.3.0"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            body = resp.read(65536).decode("utf-8", "replace").strip()
        try:
            data = json.loads(body)
            if isinstance(data, dict) and data.get("fase"):
                return data
        except ValueError:
            pass
        # aceita texto "fase=winpe pct=70 ..." tambem
        out = {}
        for tok in body.replace("\n", " ").split():
            if "=" in tok:
                k, v = tok.split("=", 1)
                out[k] = v
        return out or None
    except Exception:
        return None


def fetch_ntfy(topic):
    """Ultimo status do relay ntfy.sh (sem hospedagem) ou None."""
    try:
        url = f"https://ntfy.sh/{topic}/json?poll=1&since=12h"
        req = urllib.request.Request(url, headers={"User-Agent": "winarm-monitor/0.3.0"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            body = resp.read(262144).decode("utf-8", "replace")
        last = None
        for line in body.splitlines():
            try:
                msg = json.loads(line).get("message", "")
            except ValueError:
                continue
            try:
                data = json.loads(msg)
                if isinstance(data, dict) and data.get("fase"):
                    last = data
                    continue
            except ValueError:
                pass
            out = {}
            for tok in msg.split():
                if "=" in tok:
                    k, v = tok.split("=", 1)
                    out[k] = v
            if out.get("fase"):
                last = out
        return last
    except Exception:
        return None


class Timeline:
    def __init__(self, stall_minutes):
        self.start = time.monotonic()
        self.last_evidence = self.start
        self.stall_sec = stall_minutes * 60
        self.stall_alerted = False
        self.seen_checkpoints = set()

    def elapsed(self):
        return time.monotonic() - self.start

    def event(self, msg, evidence=True):
        print(f"[{now_str()}] (+{fmt_elapsed(self.elapsed())}) {msg}", flush=True)
        if evidence:
            self.last_evidence = time.monotonic()
            self.stall_alerted = False

    def tick(self):
        el = self.elapsed()
        for minutes, label in CHECKPOINTS:
            if el >= minutes * 60 and minutes not in self.seen_checkpoints:
                self.seen_checkpoints.add(minutes)
                self.event(f"CHECKPOINT {minutes} min: esperado agora - {label}. "
                           "Se a evidencia acima nao mostra isso, olhe a console serial.",
                           evidence=False)
        quiet = time.monotonic() - self.last_evidence
        if quiet >= self.stall_sec and not self.stall_alerted:
            self.stall_alerted = True
            self.event(f"ALERTA: sem evidencia nova ha {fmt_elapsed(quiet)}. "
                       "Isso NAO significa que esta progredindo. "
                       "Hora de olhar a console serial da Oracle (grub>/WinPE/Setup).",
                       evidence=False)


def infer_stage(ssh, rdp, status):
    """Etapa inferida SOMENTE de evidencia positiva."""
    if status and status.get("fase"):
        pct = status.get("pct", "?")
        return f"beacon: fase={status['fase']} pct={pct}"
    if rdp:
        return "Windows de pe (RDP aberto)"
    if ssh:
        return "Linux acessivel (SSH aberto)"
    return "sem evidencia (SSH e RDP fechados; pode ser reboot, WinPE, Setup ou travamento)"


def run_monitor(args):
    tl = Timeline(args.stall_minutes)
    tl.event(f"Monitorando {args.host} SSH:{args.ssh_port} RDP:{args.rdp_port} "
             f"a cada {args.interval}s. Ctrl+C para sair.", evidence=False)
    prev = None
    deadline = time.monotonic() + args.duration if args.duration else None
    while True:
        ssh = port_open(args.host, args.ssh_port)
        rdp = port_open(args.host, args.rdp_port)
        status = fetch_status(args.status_url, args.token) if args.status_url else None
        if args.ntfy_topic:
            status = fetch_ntfy(args.ntfy_topic) or status
        state = (ssh, rdp, (status or {}).get("fase"), (status or {}).get("pct"))
        if state != prev:
            if prev is not None:
                if ssh != prev[0]:
                    tl.event(f"SSH {'ABRIU' if ssh else 'FECHOU'} "
                             f"({'Linux responde' if ssh else 'reboot ou Linux apagado'})")
                if rdp != prev[1]:
                    tl.event(f"RDP {'ABRIU - Windows respondendo!' if rdp else 'fechou'}")
                if state[2] != prev[2] and state[2]:
                    tl.event(f"Beacon recebido: fase={state[2]} pct={state[3]}")
            else:
                tl.event(f"Estado inicial: SSH={'aberto' if ssh else 'fechado'} "
                         f"RDP={'aberto' if rdp else 'fechado'}"
                         + (f" beacon fase={state[2]} pct={state[3]}" if state[2] else ""))
            tl.event(f"Etapa inferida: {infer_stage(ssh, rdp, status)}", evidence=False)
            prev = state
        tl.tick()
        if args.once or (deadline and time.monotonic() >= deadline):
            break
        time.sleep(args.interval)
    tl.event("Monitor encerrado.", evidence=False)
    return 0


def run_demo(args):
    """Simulacao comprimida para ver a cara do monitor sem servidor."""
    tl = Timeline(args.stall_minutes)
    tl.event("DEMO: simulacao local, nenhum servidor real e consultado.", evidence=False)
    script = [
        (0.2, "Estado inicial: SSH=aberto RDP=fechado beacon fase=dependencias pct=10"),
        (0.4, "Beacon recebido: fase=bootwim pct=75"),
        (0.4, "Beacon recebido: fase=dryrun-disparado pct=90"),
        (0.4, "SSH FECHOU (reboot ou Linux apagado)"),
        (0.4, "Etapa inferida: sem evidencia (SSH e RDP fechados; pode ser reboot, WinPE, Setup ou travamento)"),
        (0.6, "Beacon recebido: fase=winpe-drvload pct=97"),
        (0.4, "Beacon recebido: fase=setup-iniciado pct=98"),
        (0.8, "RDP ABRIU - Windows respondendo!"),
        (0.2, "Beacon recebido: fase=windows-pronto pct=100"),
        (0.2, "Etapa inferida: beacon: fase=windows-pronto pct=100"),
    ]
    for delay, msg in script:
        time.sleep(delay)
        tl.event(msg, evidence=("inferida" not in msg))
    tl.event("DEMO fim. Numa instalacao real os tempos sao minutos, nao segundos; "
             "os checkpoints de 5/15/40 min e o alerta de silencio valem de verdade.",
             evidence=False)
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description="Acompanha a instalacao Oracle WinARM (SSH/RDP/beacon).")
    p.add_argument("host", nargs="?", help="IP publico da instancia Oracle")
    p.add_argument("--interval", type=int, default=30, help="segundos entre polls (padrao 30)")
    p.add_argument("--duration", type=int, default=0, help="parar apos N segundos (0 = ate Ctrl+C)")
    p.add_argument("--once", action="store_true", help="um unico poll e sai")
    p.add_argument("--ssh-port", type=int, default=22)
    p.add_argument("--rdp-port", type=int, default=3389)
    p.add_argument("--status-url", default="", help="URL que devolve o ultimo status (JSON ou fase=.. pct=..)")
    p.add_argument("--token", default="", help="token do beacon (vai como ?token=)")
    p.add_argument("--ntfy-topic", default="",
                   help="topico do relay ntfy.sh impresso pelo instalador (sem hospedagem)")
    p.add_argument("--stall-minutes", type=float, default=12,
                   help="minutos sem evidencia nova antes do alerta (padrao 12)")
    p.add_argument("--demo", action="store_true", help="simulacao local, sem servidor")
    args = p.parse_args(argv)
    if args.demo:
        return run_demo(args)
    if not args.host:
        p.error("informe o IP publico da instancia (ou use --demo)")
    try:
        return run_monitor(args)
    except KeyboardInterrupt:
        print("\nInterrompido pelo usuario.")
        return 130


if __name__ == "__main__":
    sys.exit(main())
