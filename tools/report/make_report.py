"""Render the HPC Tech health report PDF outside the browser console.

Same layout as the console's "Riport nyomtatása / PDF" button: it loads
relay/console.html in headless Chromium, feeds it the report JSON returned by
the health check (support_health_report or the agent's 'health' message) and
prints the page to A4 PDF.

  python3 make_report.py --report report.json --out Gepallapot.pdf \
      [--customer "Példa Kft."] [--note "SSD-csere javasolt..."]

report.json: {"generated", "machine"/"Machine", "items"/"Items", "pending_updates"/"Pending"}
Needs: pip install playwright && playwright install chromium
"""
import argparse, json, pathlib, sys, urllib.request

HERE = pathlib.Path(__file__).resolve()
CONSOLE = HERE.parents[2] / 'relay' / 'console.html'
RAW = 'https://raw.githubusercontent.com/hagyopatrik/hpctech-support/main/relay/console.html'


def normalise(r: dict) -> dict:
    return {
        'Generated': r.get('Generated') or r.get('generated') or '',
        'Machine': r.get('Machine') or r.get('machine') or {},
        'Items': r.get('Items') or r.get('items') or [],
        'Pending': r.get('Pending') or r.get('pending_updates') or [],
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--report', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--customer', default='')
    ap.add_argument('--note', default='')
    a = ap.parse_args()
    report = normalise(json.loads(pathlib.Path(a.report).read_text(encoding='utf-8')))
    if not report['Items']:
        sys.exit('report has no items')
    html = CONSOLE.read_text(encoding='utf-8') if CONSOLE.exists() else urllib.request.urlopen(RAW, timeout=30).read().decode('utf-8')

    from playwright.sync_api import sync_playwright
    with sync_playwright() as p:
        b = p.chromium.launch()
        pg = b.new_page()
        pg.route('**/api/me', lambda r: r.fulfill(status=401, body='{}'))
        pg.route('http://report.local/', lambda r: r.fulfill(status=200, body=html, content_type='text/html'))
        pg.goto('http://report.local/')
        pg.evaluate("""([rep, customer, note]) => {
            startSession('000000000', rep.Machine.Pc || 'PC');
            agentMsg({ T: 'health', Report: rep });
            document.getElementById('hCustomer').value = customer;
            document.getElementById('hNote').value = note;
            buildPrint();
        }""", [report, a.customer, a.note])
        pg.emulate_media(media='print')
        pg.pdf(path=a.out, format='A4', print_background=True)
        b.close()
    print(a.out)
    return 0


if __name__ == '__main__':
    sys.exit(main())
