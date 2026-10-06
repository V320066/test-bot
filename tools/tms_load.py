#!/usr/bin/env python3
"""
tms_load.py - move a TMS load through status transitions by calling the
non-prod Azure APIM transportLoadUpdates endpoint.

README
------
Requirements: Python 3, the `requests` package (pip install requests), and
the APIM subscription key in the TMS_APIM_KEY environment variable:

    set TMS_APIM_KEY=<key>            (cmd)
    $env:TMS_APIM_KEY = '<key>'       (PowerShell)
    export TMS_APIM_KEY=<key>         (bash)

Usage:

    python tms_load.py <action> --load-id X [--plan-id Y] [--carrier-id Z] [--dry-run]

Actions:

    open        LoadReturnToOpen      needs --plan-id
    planned     SetLoadToPlanned
    tendered    Tender
    accepted    TenderAccept          needs --carrier-id
    all         open -> planned -> tendered -> accepted, stops on the first failure

Examples:

    python tms_load.py open     --load-id 23734518 --plan-id 9999
    python tms_load.py planned  --load-id 23734518
    python tms_load.py tendered --load-id 23734518
    python tms_load.py accepted --load-id 23734518 --carrier-id WENL
    python tms_load.py all      --load-id 23734518 --plan-id 9999 --carrier-id WENL
    python tms_load.py tendered --load-id 23734518 --dry-run

Output: for each call the HTTP status code and the raw response body,
verbatim. Exit code 0 when every call returned 2xx, 1 on a non-2xx response
or a transport error, 2 on a usage error. --dry-run prints the URL, the
headers (key masked) and the final JSON body, and sends nothing.

The subscription key is never printed unmasked and never stored in the file.
"""

import argparse
import copy
import json
import os
import sys

try:
    import requests
except ImportError:  # pragma: no cover
    sys.stderr.write("the 'requests' package is required: pip install requests\n")
    sys.exit(2)

# The path keeps its %2F encoding EXACTLY as written. The prepared request's
# URL is overwritten with this literal after preparation (see build_request)
# so nothing in the HTTP library can decode or re-encode it.
URL = "https://apim-tms-non-prod.azure-api.net/v1/Post/dp%2Finteractive%2FtransportLoadUpdates%2Fv1"

KEY_ENV_VAR = "TMS_APIM_KEY"

ACTION_ORDER = ["open", "planned", "tendered", "accepted"]

# Placeholder tokens used inside the templates. Substitution walks the
# structure and replaces whole string values; it never touches raw JSON text.
LOAD_ID = "{{loadId}}"
PLAN_ID = "{{planId}}"
CARRIER_ID = "{{carrierId}}"

# ---------------------------------------------------------------------------
# Payload templates, exactly as specified. Open and Planned are JSON ARRAYS;
# Tendered and Tender Accepted are single OBJECTS.
# ---------------------------------------------------------------------------

# 1. Open (LoadReturnToOpen)
OPEN_TEMPLATE = [
    {
        "documentActionCode": "CHANGE_BY_REFRESH",
        "transportLoadUpdateId": LOAD_ID,
        "updateTypeCode": "LoadReturnToOpen",
        "loadReturnToOpen": [
            {
                "transportLoadId": LOAD_ID,
                "planId": PLAN_ID,
            }
        ],
    }
]

# 2. Planned (SetLoadToPlanned)
PLANNED_TEMPLATE = [
    {
        "documentActionCode": "CHANGE_BY_REFRESH",
        "transportLoadUpdateId": LOAD_ID,
        "updateTypeCode": "SetLoadToPlanned",
        "setLoadToPlanned": {
            "transportLoadId": [
                LOAD_ID,
            ],
            "autoTenderLoad": False,
        },
    }
]

# 3. Tendered (Tender)
TENDERED_TEMPLATE = {
    "documentActionCode": "CHANGE_BY_REFRESH",
    "transportLoadUpdateId": LOAD_ID,
    "updateTypeCode": "Tender",
    "tenderMaintain": {
        "autoAcceptControlCode": "AUTOACCEPTCTRL_NULL",
        "loadTenderData": {
            "transportLoadId": LOAD_ID,
        },
    },
}

# 4. Tender Accepted (TenderAccept)
ACCEPTED_TEMPLATE = {
    "documentActionCode": "CHANGE_BY_REFRESH",
    "transportLoadUpdateId": LOAD_ID,
    "updateTypeCode": "TenderAccept",
    "tenderMaintain": {
        "loadTenderData": {
            "transportLoadId": LOAD_ID,
            "carrierId": CARRIER_ID,
            "tenderAcceptedBy": "EDI",
        },
    },
}

TEMPLATES = {
    "open": OPEN_TEMPLATE,
    "planned": PLANNED_TEMPLATE,
    "tendered": TENDERED_TEMPLATE,
    "accepted": ACCEPTED_TEMPLATE,
}

# Which optional argument each action needs.
REQUIRES = {
    "open": "plan_id",
    "accepted": "carrier_id",
}


# ---------------------------------------------------------------------------
# Template substitution
# ---------------------------------------------------------------------------

def substitute(node, values):
    """Return ``node`` with placeholder string values replaced.

    Only whole string values equal to a placeholder are replaced; keys and
    other strings are untouched. Works on nested dicts and lists.
    """
    if isinstance(node, dict):
        return dict((k, substitute(v, values)) for k, v in node.items())
    if isinstance(node, list):
        return [substitute(v, values) for v in node]
    if isinstance(node, str) and node in values:
        return values[node]
    return node


def find_placeholders(node, found=None):
    """Collect every placeholder string still present in ``node``."""
    if found is None:
        found = set()
    if isinstance(node, dict):
        for v in node.values():
            find_placeholders(v, found)
    elif isinstance(node, list):
        for v in node:
            find_placeholders(v, found)
    elif isinstance(node, str) and node.startswith("{{") and node.endswith("}}"):
        found.add(node)
    return found


def build_body(action, load_id, plan_id, carrier_id):
    values = {LOAD_ID: load_id}
    if plan_id is not None:
        values[PLAN_ID] = plan_id
    if carrier_id is not None:
        values[CARRIER_ID] = carrier_id
    body = substitute(copy.deepcopy(TEMPLATES[action]), values)
    left = find_placeholders(body)
    if left:
        raise ValueError(
            "action '%s' still has unfilled placeholders: %s" % (action, ", ".join(sorted(left)))
        )
    return body


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

def mask(key):
    if not key:
        return "<missing>"
    if len(key) <= 8:
        return "*" * len(key)
    return key[:4] + "*" * (len(key) - 8) + key[-4:]


def build_request(body, key):
    headers = {
        "Content-Type": "application/json",
        "Ocp-Apim-Subscription-Key": key,
    }
    data = json.dumps(body, separators=(",", ":")).encode("utf-8")
    req = requests.Request("POST", URL, headers=headers, data=data)
    prep = req.prepare()
    # requests leaves %2F alone in practice, but the brief says the library
    # must not get a vote: pin the URL to the literal and prove it.
    prep.url = URL
    if prep.url != URL:
        raise RuntimeError("prepared URL drifted from the literal: %s" % prep.url)
    return prep, headers


def print_dry_run(action, prep, headers, body):
    print("=== DRY RUN: %s ===" % action)
    print("POST %s" % prep.url)
    for name, value in headers.items():
        if name.lower() == "ocp-apim-subscription-key":
            value = mask(value)
        print("%s: %s" % (name, value))
    print()
    print(json.dumps(body, indent=2))
    print()


def send(action, prep, timeout):
    with requests.Session() as session:
        resp = session.send(prep, timeout=timeout)
    print("=== %s -> HTTP %s ===" % (action, resp.status_code))
    # Verbatim: the raw body, never summarised or truncated.
    print(resp.text)
    print()
    return resp


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def parse_args(argv):
    p = argparse.ArgumentParser(
        description="Move a TMS load through status transitions via the non-prod APIM endpoint.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "actions: open (needs --plan-id), planned, tendered, accepted (needs --carrier-id),\n"
            "         all = open -> planned -> tendered -> accepted, stopping on the first failure\n"
            "the subscription key is read from $%s" % KEY_ENV_VAR
        ),
    )
    p.add_argument("action", choices=ACTION_ORDER + ["all"])
    p.add_argument("--load-id", required=True, help="TMS load id (transportLoadId)")
    p.add_argument("--plan-id", help="plan id; required for 'open' (and 'all')")
    p.add_argument("--carrier-id", help="carrier id; required for 'accepted' (and 'all')")
    p.add_argument("--dry-run", action="store_true",
                   help="print URL, headers (key masked) and body; send nothing")
    p.add_argument("--timeout", type=float, default=60.0, help="HTTP timeout in seconds (default 60)")
    return p.parse_args(argv)


def main(argv=None):
    args = parse_args(sys.argv[1:] if argv is None else argv)
    actions = ACTION_ORDER if args.action == "all" else [args.action]

    missing = []
    for a in actions:
        need = REQUIRES.get(a)
        if need and getattr(args, need) is None:
            missing.append("--%s is required for '%s'" % (need.replace("_", "-"), a))
    if missing:
        for m in missing:
            sys.stderr.write("error: %s\n" % m)
        return 2

    key = os.environ.get(KEY_ENV_VAR, "")
    if not key and not args.dry_run:
        sys.stderr.write("error: environment variable %s is not set\n" % KEY_ENV_VAR)
        return 2

    for a in actions:
        try:
            body = build_body(a, args.load_id, args.plan_id, args.carrier_id)
        except ValueError as e:
            sys.stderr.write("error: %s\n" % e)
            return 2
        prep, headers = build_request(body, key)

        if args.dry_run:
            print_dry_run(a, prep, headers, body)
            continue

        try:
            resp = send(a, prep, args.timeout)
        except requests.RequestException as e:
            sys.stderr.write("error: %s failed to send: %s\n" % (a, e))
            return 1
        if not (200 <= resp.status_code < 300):
            sys.stderr.write("error: %s returned HTTP %s; stopping\n" % (a, resp.status_code))
            return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
