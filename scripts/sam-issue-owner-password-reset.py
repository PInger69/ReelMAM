#!/usr/bin/env python3
"""Issue a five-minute, single-use password reset for the configured host owner.
Run only as the authenticated host OS administrator. No password is read or printed.
"""
import argparse,hashlib,pathlib,secrets,sqlite3,subprocess
p=argparse.ArgumentParser(description=__doc__);p.add_argument('--email',required=True);args=p.parse_args()
email=args.email.strip().lower()
owner=subprocess.check_output(['/usr/bin/defaults','read','com.stradaxr.mam','samAccountOwnerEmail'],text=True).strip().lower()
if email != owner:raise SystemExit('This recovery command is restricted to the configured host owner.')
root=pathlib.Path.home()/'Library/Application Support/StradaXR MAM'
code=secrets.token_urlsafe(24)
with sqlite3.connect('file:'+str(root/'Remote/accounts.sqlite')+'?mode=rw',uri=True,timeout=5) as db:
 db.execute('BEGIN IMMEDIATE')
 row=db.execute('SELECT id FROM hostUser WHERE email=? AND disabled=0 AND approvedAt IS NOT NULL',(email,)).fetchone()
 if not row:raise SystemExit('No approved owner account is available.')
 db.execute('UPDATE hostPasswordReset SET consumed=1 WHERE userID=?',(row[0],))
 db.execute("INSERT INTO hostPasswordReset(tokenHash,userID,expiresAt) VALUES(?,?,strftime('%Y-%m-%d %H:%M:%f','now','+5 minutes'))",(hashlib.sha256(code.encode()).hexdigest(),row[0]))
print(code)
