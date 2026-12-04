#!/usr/bin/env python3
"""Approve an existing registration for the host-configured owner; run as the host OS account.
Does not create accounts, set passwords, or grant an arbitrary address administrator access.
"""
import argparse
import pathlib
import sqlite3
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--email', required=True)
args = parser.parse_args()
email = args.email.strip().lower()
configured = subprocess.check_output(['/usr/bin/defaults','read','com.stradaxr.mam','samAccountOwnerEmail'], text=True).strip().lower()
if email != configured:
    raise SystemExit('Address does not match the locally configured host administrator.')
parent = pathlib.Path.home()/'Library/Application Support'
root = parent/'StradaXR MAM'
if not root.exists():
    root = parent/'StadaXR MAM'
path = root/'Remote/accounts.sqlite'
if not path.is_file():
    raise SystemExit('Account store is not present. Start the updated host and register in the Client first.')
with sqlite3.connect('file:'+str(path)+'?mode=rw', uri=True, timeout=5) as db:
    db.execute('BEGIN IMMEDIATE')
    row = db.execute('SELECT id,disabled,approvedAt FROM hostUser WHERE email=? COLLATE NOCASE',(email,)).fetchone()
    if not row:
        raise SystemExit('No registration exists for this address. Register in the Client first.')
    if row[1]:
        raise SystemExit('Account is disabled; review it on the host before enabling it.')
    db.execute("UPDATE hostUser SET approvedAt=COALESCE(approvedAt,strftime('%Y-%m-%d %H:%M:%f','now')) WHERE id=?",(row[0],))
print('Approved the existing host administrator registration. Sign in with its chosen password.')
