#!/bin/sh
# Figuren-Helfer einrichten:  sh helfer.sh <Schlüssel>      entfernen:  sh helfer.sh aus
# Richtet einen kleinen Dienst auf dem Drucker ein, der Druck-Berichte im eigenen WLAN bereitstellt.
# Ändert keine Datei von Klipper, Moonraker, Fluidd oder Elegoo.
A=/usr/local/lib/figuren-helfer; B=/opt/figuren-helfer; D=/var/lib/figuren-helfer; S=/etc/systemd/system; N=figuren-helfer
ende() { echo "$1"; exit "${2:-1}"; }
[ "$(id -u)" = 0 ] || ende "Das Passwort stimmt nicht oder es fehlen die Rechte."
command -v systemctl >/dev/null || ende "Auf diesem Drucker läuft ein System, das der Helfer noch nicht kennt (kein systemd)."
if [ "$1" = aus ]; then
  rm -f /etc/cron.d/figuren-helfer
  systemctl disable --now figuren-helfer-heil.timer figuren-helfer-heil.service figuren-helfer.service >/dev/null 2>&1
  rm -f /etc/systemd/system/figuren-helfer.service /etc/systemd/system/figuren-helfer-heil.service /etc/systemd/system/figuren-helfer-heil.timer
  rm -rf /usr/local/lib/figuren-helfer
  rm -rf /opt/figuren-helfer
  rm -rf /var/lib/figuren-helfer
  systemctl daemon-reload
  ende "ENTFERNT. Auf dem Drucker ist nichts mehr vom Helfer." 0
fi
[ -n "$1" ] || ende "In der Zeile fehlt der Schlüssel. Bitte noch einmal aus der App kopieren."
command -v python3 >/dev/null || ende "Auf dem Drucker fehlt python3."
python3 -c 'import sys,ssl;sys.exit(sys.version_info<(3,7))' || ende "Python auf dem Drucker ist zu alt (gebraucht wird 3.7)."
command -v openssl >/dev/null || ende "Auf dem Drucker fehlt openssl."
[ "$(date +%Y)" -ge 2026 ] || ende "Die Uhr vom Drucker geht falsch. Lass ihn kurz ans Internet und versuch es noch einmal."
python3 - <<'PY' || ende "Der Drucker druckt gerade. Bitte nach dem Druck noch einmal antippen."
import json,sys,urllib.request
try: s=json.load(urllib.request.urlopen('http://127.0.0.1:7125/printer/objects/query?print_stats',timeout=6))['result']['status']['print_stats']['state']
except Exception: s=''
sys.exit(s in ('printing','paused'))
PY
# Der Dienst läuft unter demselben Namen wie Moonraker, damit er das Protokoll lesen darf
U=$(ps -eo user:32,args | awk '/[m]oonraker/ && $1!="root" && !/awk/ {print $1; exit}')
[ -n "$U" ] || { id mks >/dev/null 2>&1 && U=mks; }
[ -n "$U" ] || U="${SUDO_USER:-root}"
mkdir -p "$A" "$B" "$D/berichte" "$S" || ende "Auf dem Drucker ist kein Platz."
cat > "$A/helfer.py" <<'PYTHON_ENDE'
#!/usr/bin/env python3
"""Figuren-Helfer: schneidet nach jedem Druck den passenden Teil aus dem Protokoll des Druckers
und gibt ihn im eigenen WLAN an die Figuren-Werkstatt weiter. Liest nur, ändert nichts am Drucker,
arbeitet nie während eines Drucks und lädt nichts aus dem Internet."""
import glob, gzip, hashlib, json, os, re, shutil, socket, ssl, subprocess, sys, threading, time
import urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

V = 1
U = os.environ
DATEN = U.get('FH_DATEN', '/var/lib/figuren-helfer')
MOON = U.get('FH_MOON', 'http://127.0.0.1:7125')
P_HTTPS, P_HTTP = int(U.get('FH_HTTPS', 8765)), int(U.get('FH_HTTP', 8766))
APP = U.get('FH_APP', 'https://marvelous1010.github.io')
TAKT, RUHE = float(U.get('FH_TAKT', 15)), float(U.get('FH_RUHE', 100))
ABLAGE = os.path.join(DATEN, 'berichte')
HOECHSTENS, PLATZ = 60, 80 << 20
schloss = threading.Lock()
lage = {'state': '', 'sucht': False, 'geschaut': 0}


def sag(*a):
    print(*a, flush=True)


def lies_json(p, sonst):
    try:
        with open(p) as f:
            return json.load(f)
    except (OSError, ValueError):
        return sonst


def schreib(p, b):
    t = p + '.neu'
    with open(t, 'wb') as f:
        f.write(b)
    os.replace(t, p)


def schreib_json(p, o):
    schreib(p, json.dumps(o).encode())


# ---------- Adresse und Ausweis (Zertifikat) ----------
def eigene_ip():
    if U.get('FH_IP'):
        return U['FH_IP']
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(('10.255.255.255', 1))
        return s.getsockname()[0]
    except OSError:
        return ''
    finally:
        s.close()


def openssl(*a):
    subprocess.run(['openssl'] + list(a), check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def ausweis(schluessel=None):
    """Eigener Aussteller, der nur für die eine Adresse dieses Druckers gelten darf.
    Mit demselben Schlüssel entsteht nach einem kompletten Zurücksetzen wieder derselbe Aussteller."""
    k, c, s, z, m = (os.path.join(DATEN, n) for n in ('ca.key', 'ca.crt', 'drucker.key', 'drucker.crt', 'ausweis.json'))
    ip, jetzt, alt = eigene_ip(), time.time(), lies_json(m, {})
    if not ip or jetzt < 1767225600:  # kein Netz, oder die Uhr ist noch nicht gestellt
        return alt.get('ip', '')
    os.umask(0o077)
    if schluessel:
        n = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551
        w = int.from_bytes(hashlib.sha512(b'figuren-helfer|' + schluessel.encode()).digest(), 'big') % (n - 1) + 1
        inhalt = b'\x02\x01\x01\x04\x20' + w.to_bytes(32, 'big') + b'\xa0\x0a\x06\x08' + bytes.fromhex('2a8648ce3d030107')
        schreib(k + '.der', b'\x30' + bytes([len(inhalt)]) + inhalt)
        openssl('ec', '-inform', 'DER', '-in', k + '.der', '-out', k + '.neu')
        os.remove(k + '.der')
        with open(k + '.neu', 'rb') as f:
            neu = f.read()
        try:
            with open(k, 'rb') as f:
                gleich = f.read() == neu
        except OSError:
            gleich = False
        os.replace(k + '.neu', k)
        if not gleich:
            alt = {}
    elif not os.path.exists(k):
        openssl('ecparam', '-name', 'prime256v1', '-genkey', '-noout', '-out', k)
        alt = {}
    if alt.get('ip') != ip or not os.path.exists(c):
        cfg = os.path.join(DATEN, 'ca.cnf')
        schreib(cfg, ('[req]\ndistinguished_name=n\nprompt=no\nx509_extensions=e\n[n]\nCN=Figuren-Helfer %s\n[e]\n'
                      'basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign\nsubjectKeyIdentifier=hash\n'
                      'nameConstraints=critical,permitted;IP:%s/255.255.255.255,permitted;DNS:figuren-helfer.invalid\n' % (ip, ip)).encode())
        openssl('req', '-x509', '-new', '-sha256', '-key', k, '-days', '3650', '-config', cfg, '-out', c)
        alt = {}
    if alt.get('ip') != ip or alt.get('bis', 0) - jetzt < 30 * 86400 or not os.path.exists(z):
        cfg = os.path.join(DATEN, 'drucker.cnf')
        schreib(cfg, ('[req]\ndistinguished_name=n\nprompt=no\n[n]\nCN=Figuren Helfer im Drucker\n[e]\nbasicConstraints=critical,CA:FALSE\n'
                      'keyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:%s\n'
                      'subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' % ip).encode())
        openssl('ecparam', '-name', 'prime256v1', '-genkey', '-noout', '-out', s + '.neu')
        openssl('req', '-new', '-sha256', '-key', s + '.neu', '-config', cfg, '-out', z + '.csr')
        openssl('x509', '-req', '-sha256', '-in', z + '.csr', '-CA', c, '-CAkey', k, '-set_serial', str(int(jetzt * 1000)),
                '-days', '397', '-extfile', cfg, '-extensions', 'e', '-out', z + '.neu')
        os.replace(s + '.neu', s)
        os.replace(z + '.neu', z)
        os.remove(z + '.csr')
        schreib_json(m, {'ip': ip, 'bis': jetzt + 397 * 86400})
    return ip


# ---------- Drucker fragen ----------
def frag(weg, zeit=6):
    with urllib.request.urlopen(MOON + weg, timeout=zeit) as r:
        return json.loads(r.read().decode('utf-8', 'replace')).get('result')


def stand():
    """state: printing, paused, complete, cancelled, error, standby; weg = Klipper steht; '' = keine Antwort"""
    try:
        s = frag('/printer/objects/query?print_stats&virtual_sdcard')['status']
    except urllib.error.HTTPError:
        return {'state': 'weg'}
    except (OSError, ValueError, KeyError, TypeError):
        return {'state': ''}
    p, v = s.get('print_stats') or {}, s.get('virtual_sdcard') or {}
    return {'state': p.get('state') or 'standby', 'datei': p.get('filename') or '', 'anteil': round(float(v.get('progress') or 0), 4),
            'dauer': round(float(p.get('total_duration') or 0)), 'druck': round(float(p.get('print_duration') or 0))}


def protokolle():
    p = U.get('FH_LOG', '')
    if not p:
        try:
            p = (frag('/printer/info') or {}).get('log_file') or ''
        except (OSError, ValueError, AttributeError):
            p = ''
        merk = os.path.join(DATEN, 'log.json')
        if not p:
            p = lies_json(merk, '')
        elif lies_json(merk, '') != p:
            schreib_json(merk, p)
    if not p:
        return []
    alt = [q for q in glob.glob(p + '.20*') if re.search(r'\.\d{4}-\d\d-\d\d$', q)]
    return [q for q in sorted(alt) + [p] if os.path.isfile(q) and time.time() - os.path.getmtime(q) < 7 * 86400]


def merk_uhr():
    """Die Uhr des Druckers springt nach dem Einschalten oft erst spät auf die richtige Zeit.
    Darum merkt sich der Helfer für jedes Einschalten den wahren Abstand."""
    p = os.path.join(DATEN, 'uhr.json')
    l = lies_json(p, [])
    try:
        with open('/proc/sys/kernel/random/boot_id') as f:
            b = f.read().strip()
    except OSError:
        b = '?'
    m = time.clock_gettime(time.CLOCK_MONOTONIC_RAW) + float(U.get('FH_MONO', 0))
    e = {'boot': b, 'off': time.time() - m, 'bis': m}
    if l and l[-1]['boot'] == b:
        l[-1] = e
    else:
        l = (l + [e])[-12:]
    schreib_json(p, l)
    return l


# ---------- Protokoll in Drucke schneiden ----------
WICHTIG = ('sd_pos=', 'sysload=', 'cputime=', 'memavail=', 'print_time=', 'buffer_time=', 'print_stall=', 'bytes_retransmit=',
           'bytes_invalid=', 'target=', 'temp=', 'pwm=')
MONAT = dict(Jan=1, Feb=2, Mar=3, Apr=4, May=5, Jun=6, Jul=7, Aug=8, Sep=9, Oct=10, Nov=11, Dec=12)


def duenn(z):
    t = z.split()
    return ' '.join(t[:2] + [w for w in t[2:] if w.endswith(':') or w.startswith(WICHTIG)])


def datum(z):
    m = re.search(r'(\w{3})\s+(\d+)\s+(\d+):(\d+):(\d+)\s+(\d{4})', z)
    try:
        return time.mktime((int(m.group(6)), MONAT[m.group(1)], int(m.group(2)), int(m.group(3)), int(m.group(4)), int(m.group(5)), 0, 0, -1))
    except (AttributeError, KeyError, ValueError, OverflowError):
        return 0


def schneide(pfade, kennt, live):
    """kennt(t, zeit): schon gesichert? Liefert neue Drucke; ihre Zeilen liegen gepackt in Dateien."""
    abschn, neu, ring, kopf = [], [], [], []
    t, c, roll, cfg, fertig, cur = 0.0, None, 0, False, False, None

    def zu():
        nonlocal cur
        if cur:
            cur.pop('f').close()
            neu.append(cur)
            cur = None

    for p in pfade:
        with open(p, 'rb') as f:
            for roh in f:
                z = roh.decode('utf-8', 'replace').rstrip('\r\n')
                if not z:
                    continue
                if z.startswith('Stats '):
                    try:
                        t = float(z[6:z.index(':', 6)])
                    except ValueError:
                        continue
                    if roll:
                        c, roll = roll - t, 0
                    if not abschn or t < abschn[-1]['bis']:
                        abschn.append({'ab': t, 'bis': t})
                    abschn[-1]['bis'] = t
                    if not cur:
                        ring.append(duenn(z))
                        del ring[:-30]
                        continue
                    if cur['ende'] and t - cur['ende'] > 180:
                        if t - cur['ende'] > 28800:
                            zu()
                            continue
                        if t - cur['letzt'] < 10:
                            continue
                    cur['letzt'] = t
                    if not cur['ende']:
                        cur['bis'] = t
                    cur['f'].write(duenn(z) + '\n')
                    continue
                if cfg:
                    cfg = not z.startswith('=====')
                    continue
                if z.startswith('===== Config file'):
                    cfg = True
                    continue
                if z.startswith('=============== Log rollover'):
                    roll = datum(z)
                    continue
                m = re.match(r'Start printer at .*?\((-?[\d.]+) (-?[\d.]+)\)', z)
                if m:
                    c, t = float(m.group(1)) - float(m.group(2)), float(m.group(2))
                    abschn.append({'ab': t, 'bis': t})
                    if cur:
                        cur['f'].write(z + '\n')
                        zu()
                    ring = []
                    continue
                if z.startswith('Starting Klippy'):
                    kopf = []
                m = re.match(r"((?:Git version|CPU|Python|Linux|Device)|Loaded MCU '\w+')", z)
                if m:
                    kopf = [q for q in kopf if not q.startswith(m.group(1))][-9:] + [z[:400]]
                m = re.match(r'Starting SD card print \(position (\d+)\)', z)
                if m and (int(m.group(1)) == 0 or not cur):
                    zu()
                    fertig = False
                    if not abschn:
                        abschn.append({'ab': t, 'bis': t})
                    w = live if c is None else c
                    if not kennt(t, t + w):
                        n = os.path.join(ABLAGE, 'neu%d.gz' % len(neu))
                        g = gzip.open(n, 'wt', compresslevel=6, encoding='utf-8')
                        g.write('Start printer at %s (%.1f %.1f)\n' % (time.asctime(time.localtime(w)), w + .1, .1))
                        g.write('\n'.join(kopf + [r for r in ring if 'SD card print' not in r] + [z]) + '\n')
                        cur = {'f': g, 'pfad': n, 'mono': t, 'c': w, 'abschn': len(abschn) - 1, 'ende': 0, 'bis': t, 'letzt': t, 'stand': ''}
                    ring = []
                    continue
                if not cur:
                    ring.append(z[:400])
                    del ring[:-30]
                    continue
                cur['f'].write(z[:900] + '\n')
                if m:
                    cur['ende'] = 0
                elif z.startswith('Finished SD card print'):
                    fertig = True
                elif z.startswith('Exiting SD card print'):
                    cur['ende'] = cur['bis'] = t
                    cur['stand'] = 'fertig' if fertig else 'halt'
    zu()
    return neu, abschn


def liste():
    l = [lies_json(p, None) for p in glob.glob(os.path.join(ABLAGE, '*.json'))]
    return sorted((b for b in l if b), key=lambda b: -b['zeit'])


def sammle():
    with schloss:
        da, uhren = liste(), merk_uhr()
        for p in glob.glob(os.path.join(ABLAGE, 'neu*')):
            os.remove(p)
        pfade = protokolle()
        if da:
            pfade = [p for p in pfade if os.path.getmtime(p) > da[0]['ende'] - 60]
        neu, abschn = schneide(pfade, lambda t, z: any(abs(b['mono'] - t) < .6 and abs(b['roh'] - z) < 2 * 86400 for b in da), uhren[-1]['off'])
        try:
            verlauf = (frag('/server/history/list?limit=60&order=desc') or {}).get('jobs') or []
        except (OSError, ValueError, AttributeError):
            verlauf = []
        namen = lies_json(os.path.join(DATEN, 'namen.json'), [])
        # Welcher Abschnitt gehört zu welchem Einschalten? Von hinten gezählt: Läuft die Zeit rückwärts, war er dazwischen aus
        g, vor = 0, None
        for a in reversed(abschn):
            if vor is not None and a['bis'] > vor + 1:
                g += 1
            vor = a['ab']
            a['off'] = uhren[-1 - g]['off'] if g < len(uhren) and a['bis'] <= uhren[-1 - g]['bis'] + 400 else None
        anfang = [j.get('start_time') or 0 for j in verlauf] + [q[0] for q in namen]
        for n in neu:
            # die Druckliste des Druckers entscheidet, welche Uhrzeit stimmt
            off = abschn[n['abschn']]['off']
            wahl = [o for o in [off, n['c']] + [u['off'] for u in reversed(uhren)] if o is not None]
            off = next((o for o in wahl if any(abs(s - n['mono'] - o) < 180 for s in anfang)), None)
            if off is None:
                off = n['c'] if abs(n['c'] - wahl[0]) > 86400 else wahl[0]
            z = n['mono'] + off
            b = {'id': str(int(z * 10)), 'zeit': round(z, 1), 'ende': round(n['bis'] + off, 1), 'mono': round(n['mono'], 1),
                 'roh': round(n['mono'] + n['c'], 1), 'datei': '', 'stand': n['stand']}
            nah = sorted((abs((j.get('start_time') or 0) - z), j.get('filename') or '', j.get('status') or '') for j in verlauf)
            if nah and nah[0][0] < 180:
                b['datei'], b['status'] = nah[0][1], nah[0][2]
            else:
                nah = sorted((abs(q[0] - z), q[1]) for q in namen)
                if nah and nah[0][0] < 300:
                    b['datei'] = nah[0][1]
            ziel = os.path.join(ABLAGE, b['id'])
            os.replace(n['pfad'], ziel + '.log.gz')
            b['groesse'] = os.path.getsize(ziel + '.log.gz')
            schreib_json(ziel + '.json', b)
            sag('Bericht', b['id'], b['datei'], b['stand'])
        summe = 0
        for i, b in enumerate(liste()):
            summe += b.get('groesse', 0)
            if i >= HOECHSTENS or summe > PLATZ or (i > 4 and shutil.disk_usage(DATEN).free < 200 << 20):
                for e in ('.json', '.log.gz'):
                    try:
                        os.remove(os.path.join(ABLAGE, b['id'] + e))
                    except OSError:
                        pass


def wache():
    warte, uhr, tag, p_namen = time.time() + min(20, RUHE), 0, time.time(), os.path.join(DATEN, 'namen.json')
    while True:
        try:
            s = stand()
            busy, war = s['state'] in ('printing', 'paused'), lage['state'] in ('printing', 'paused')
            if s['state']:
                if busy and (not war or s.get('datei') != lage.get('datei')):
                    schreib_json(p_namen, (lies_json(p_namen, []) + [[round(time.time() - s.get('dauer', 0)), s.get('datei', '')]])[-60:])
                if war and not busy:
                    warte = time.time() + RUHE
                lage['state'], lage['datei'] = s['state'], s.get('datei')
            if time.time() - uhr > 300:
                uhr = time.time()
                merk_uhr()
            if s['state'] and not busy and time.time() > warte:
                warte = time.time() + 6 * 3600
                lage['sucht'] = True
                try:
                    sammle()
                    lage['geschaut'] = time.time()
                finally:
                    lage['sucht'] = False
            if time.time() - tag > 3600 and not busy:
                tag, p = time.time(), os.path.join(DATEN, 'ausweis.json')
                alt = lies_json(p, {})
                ausweis()
                if lies_json(p, {}) != alt:
                    sag('Ausweis erneuert, starte neu')
                    os._exit(0)
        except Exception as e:  # der Helfer soll nie ganz stehen bleiben
            sag('Fehler:', repr(e))
        time.sleep(TAKT)


# ---------- Ausgabe im WLAN ----------
SEITE = """<!DOCTYPE html><html lang="de"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Figuren-Helfer</title>
<style>body{font:18px/1.45 -apple-system,system-ui,sans-serif;margin:0 auto;padding:28px 20px 60px;max-width:560px;color:#142447;background:#eef6fc}h1{font-size:27px;margin:0 0 6px}a.k{display:block;background:#1f6fb8;color:#fff;text-decoration:none;text-align:center;font-weight:700;padding:16px;border-radius:16px;margin:12px 0 4px}li{margin:0 0 18px}ol{padding-left:24px}@media(prefers-color-scheme:dark){body{background:#0c1c42;color:#eaf2ff}}</style>INHALT</html>"""
START = """<h1>Der Helfer läuft</h1><p>Jetzt muss dein iPhone ihm noch vertrauen. Das machst du nur einmal.</p><ol>
<li>Tippe auf den Knopf und dann auf <b>Zulassen</b>.<a class="k" href="/figuren.crt">Ausweis laden</a></li>
<li>Öffne die <b>Einstellungen</b> vom iPhone. Ganz oben steht <b>Profil geladen</b>. Tippe darauf, dann oben rechts auf <b>Installieren</b>.<br>Steht es nicht da: <b>Allgemein</b>, dann <b>VPN und Geräteverwaltung</b>.</li>
<li>Bleib in den Einstellungen: <b>Allgemein</b>, <b>Info</b>, ganz nach unten zu <b>Zertifikatsvertrauenseinstellungen</b>. Schalte <b>Figuren-Helfer</b> ein und tippe auf <b>Weiter</b>.</li>
<li>Komm hierher zurück und prüfe es.<a class="k" href="https://ADRESSE/ok">Prüfen</a></li></ol>
<p>Der Ausweis gilt nur für diesen einen Drucker, für keine andere Seite.</p>"""
OK = '<h1>Geklappt</h1><p>Dein iPhone vertraut dem Helfer. Schließe dieses Fenster und öffne die Figuren-Werkstatt. Ab jetzt kommen die Berichte von selbst.</p>'


class Grund(BaseHTTPRequestHandler):
    server_version, sys_version, timeout = 'Figuren-Helfer', '', 20

    def log_message(self, *a):
        pass

    def gib(self, code, art, b, mehr=()):
        self.send_response(code)
        for k, v in (('Content-Type', art), ('Content-Length', str(len(b))), ('X-Content-Type-Options', 'nosniff'), ('Cache-Control', 'no-store')) + tuple(mehr):
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)

    def seite(self, t):
        self.gib(200, 'text/html; charset=utf-8', SEITE.replace('INHALT', t).encode())


class Offen(Grund):
    """ohne Verschlüsselung: nur die Anleitung und der öffentliche Teil des Ausweises"""

    def do_GET(self):
        if self.path == '/figuren.crt':
            with open(os.path.join(DATEN, 'ca.crt')) as f:
                der = ssl.PEM_cert_to_DER_cert(f.read())
            return self.gib(200, 'application/x-x509-ca-cert', der)
        if self.path == '/':
            return self.seite(START.replace('ADRESSE', '%s:%d' % (lies_json(os.path.join(DATEN, 'ausweis.json'), {}).get('ip', ''), P_HTTPS)))
        self.gib(404, 'text/plain', b'')


class Sicher(Grund):
    def kopf(self):
        o = self.headers.get('Origin', '')
        return (('Access-Control-Allow-Origin', o), ('Vary', 'Origin')) if o == APP else (('Vary', 'Origin'),)

    def do_OPTIONS(self):
        mehr = self.kopf()
        if len(mehr) > 1:
            mehr += (('Access-Control-Allow-Methods', 'GET'), ('Access-Control-Allow-Private-Network', 'true'), ('Access-Control-Max-Age', '600'))
        self.gib(200, 'text/plain', b'', mehr)

    def do_GET(self):
        w = self.path.split('?')[0]
        if w == '/ok':
            return self.seite(OK)
        if w == '/stand':
            s = stand()
            b = [{k: v for k, v in q.items() if k not in ('mono', 'roh')} for q in liste()]
            sucht = lage['sucht'] or (lage['geschaut'] == 0 and s['state'] not in ('printing', 'paused'))
            return self.gib(200, 'application/json', json.dumps({'v': V, 'uhr': time.time(), 'drucker': s, 'berichte': b, 'sucht': sucht}).encode(), self.kopf())
        m = re.match(r'/bericht/(\d{1,15})$', w)
        if m:
            try:
                with open(os.path.join(ABLAGE, m.group(1) + '.log.gz'), 'rb') as f:
                    b = f.read()
                return self.gib(200, 'text/plain; charset=utf-8', b, self.kopf() + (('Content-Encoding', 'gzip'),))
            except FileNotFoundError:
                pass
        self.gib(404, 'text/plain', b'', self.kopf())


class Dienst(ThreadingHTTPServer):
    daemon_threads = True
    ctx = None

    def finish_request(self, s, a):
        if not self.ctx:
            return super().finish_request(s, a)
        s.settimeout(15)
        s = self.ctx.wrap_socket(s, server_side=True)
        try:
            super().finish_request(s, a)
            s.settimeout(1)
            s.unwrap()
        except (OSError, ValueError):
            pass
        finally:
            s.close()

    def handle_error(self, s, a):
        pass


def los():
    os.makedirs(ABLAGE, exist_ok=True)
    while not ausweis():
        time.sleep(10)
    a, b = Dienst(('', P_HTTPS), Sicher), Dienst(('', P_HTTP), Offen)
    a.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    a.ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    a.ctx.load_cert_chain(os.path.join(DATEN, 'drucker.crt'), os.path.join(DATEN, 'drucker.key'))
    for s in (a, b):
        threading.Thread(target=s.serve_forever, daemon=True).start()
    sag('Figuren-Helfer', V, 'läuft')
    wache()


if __name__ == '__main__':
    if sys.argv[1:2] == ['ausweis']:
        os.makedirs(ABLAGE, exist_ok=True)
        adr = ausweis(sys.stdin.readline().strip() or None)
        print(adr)
        sys.exit(0 if adr else 1)
    los()
PYTHON_ENDE
cat > "$A/$N.service" <<DIENST
[Unit]
Description=Figuren-Helfer: Druck-Berichte fuer die Figuren-Werkstatt
After=network-online.target
Wants=network-online.target
[Service]
User=$U
ExecStart=$(command -v python3) -I /usr/local/lib/figuren-helfer/helfer.py
Restart=always
RestartSec=20
Nice=19
CPUSchedulingPolicy=idle
IOSchedulingClass=idle
CPUQuota=40%
MemoryMax=120M
NoNewPrivileges=yes
ProtectSystem=full
[Install]
WantedBy=multi-user.target
DIENST
cat > "$A/$N-heil.service" <<'DIENST'
[Unit]
Description=Figuren-Helfer: stellt sich nach einem Update wieder her
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for d in /usr/local/lib /opt; do [ -f $d/figuren-helfer/heil.sh ] && exec sh $d/figuren-helfer/heil.sh; done'
DIENST
cat > "$A/$N-heil.timer" <<'DIENST'
[Unit]
Description=Figuren-Helfer: schaut alle 10 Minuten nach
[Timer]
OnBootSec=3min
OnUnitActiveSec=10min
[Install]
WantedBy=timers.target
DIENST
cat > "$A/cron" <<'DIENST'
SHELL=/bin/sh
PATH=/usr/sbin:/usr/bin:/sbin:/bin
*/10 * * * * root for d in /usr/local/lib /opt; do [ -f $d/figuren-helfer/heil.sh ] && { sh $d/figuren-helfer/heil.sh >/dev/null 2>&1; break; }; done
DIENST
cat > "$A/heil.sh" <<'HEIL'
#!/bin/sh
# Hat ein Update etwas vom Helfer geloescht, kommt es aus der zweiten Kopie zurueck. Ist alles da, passiert nichts.
PATH=$PATH:/usr/sbin:/usr/bin:/sbin:/bin
N=figuren-helfer; A=/usr/local/lib/$N; B=/opt/$N; S=/etc/systemd/system; D=/var/lib/$N; neu=0
for f in helfer.py heil.sh cron nutzer schluessel $N.service $N-heil.service $N-heil.timer; do
  if [ ! -s "$A/$f" ] && [ -s "$B/$f" ]; then mkdir -p "$A"; cp -p "$B/$f" "$A/$f"; neu=1
  elif [ ! -s "$B/$f" ] && [ -s "$A/$f" ]; then mkdir -p "$B"; cp -p "$A/$f" "$B/$f"; fi
done
for f in $N.service $N-heil.service $N-heil.timer; do cmp -s "$A/$f" "$S/$f" || { cp "$A/$f" "$S/$f" && chmod 644 "$S/$f"; neu=1; }; done
if [ -d /etc/cron.d ]; then cmp -s "$A/cron" /etc/cron.d/$N || { cp "$A/cron" /etc/cron.d/$N && chmod 644 /etc/cron.d/$N; }; fi
if [ ! -d "$D/berichte" ]; then mkdir -p "$D/berichte"; python3 -I "$A/helfer.py" ausweis < "$A/schluessel"; chown -R "$(cat "$A/nutzer")" "$D"; chmod 700 "$D"; neu=1; fi
[ $neu = 1 ] && systemctl daemon-reload
for d in $N.service $N-heil.timer; do systemctl is-enabled -q $d || systemctl enable $d; done
if [ $neu = 1 ]; then systemctl restart $N.service; else systemctl is-active -q $N.service || systemctl start $N.service; fi
systemctl is-active -q $N-heil.timer || systemctl start $N-heil.timer
exit 0
HEIL
echo "$U" > "$A/nutzer"; (umask 077; printf '%s\n' "$1" > "$A/schluessel"); cp -p "$A"/* "$B/"
IP=$(printf '%s\n' "$1" | python3 -I "$A/helfer.py" ausweis) || ende "Der Ausweis ließ sich nicht anlegen. Ist der Drucker im WLAN?"
chown -R "$U" "$D"; chmod 700 "$D"
sh "$A/heil.sh" >/dev/null 2>&1; systemctl restart $N.service
i=0; while [ $i -lt 25 ]; do python3 - <<'PY' && break
import sys,urllib.request
try: urllib.request.urlopen('http://127.0.0.1:8766/',timeout=2)
except Exception: sys.exit(1)
PY
  i=$((i+1)); sleep 1; done
[ $i -lt 25 ] || ende "Eingerichtet, aber der Helfer startet nicht: $(journalctl -u $N -n 3 --no-pager -o cat 2>/dev/null)"
echo "FERTIG. Der Helfer läuft. Öffne jetzt in Safari: http://$IP:8766"
