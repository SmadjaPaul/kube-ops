#!/usr/bin/env python3
"""Relais de reception (PRD-236) : lit la boite `relais@al.smadja.dev` chez Migadu (IMAP) et remet chaque message a
l'`email_handler` de SimpleLogin (SMTP interne) avec le destinataire d'origine en enveloppe.

Pourquoi : Cloudflare Email Routing ne sait pas faire de catch-all sur un sous-domaine ; Migadu recoit `al.smadja.dev` et
range tout dans cette boite (regle `*`). Aucun port 25 ouvert.

Reglages (environnement) : IMAP_HOST, IMAP_USER, IMAP_PASSWORD, HANDLER_HOST, HANDLER_PORT, ALIAS_DOMAIN, POLL_SECONDS.
Modules standard seulement. Aucun secret n'est journalise.
"""
import email
import email.utils
import imaplib
import json
import os
import smtplib
import sys
import time

DONE_FOLDER = "Traites"
HEARTBEAT = os.environ.get("HEARTBEAT_FILE", "/tmp/battement")
CANDIDATE_HEADERS = ("X-Original-To", "Delivered-To", "Envelope-To", "X-Envelope-To", "X-Forwarded-To", "To", "Cc")


def log(event, **kw):
    print(json.dumps({"event": event, **kw}, ensure_ascii=False), flush=True)


def recipients(msg, domain, own_mailbox):
    """Adresses du domaine des alias, dans l'ordre des en-tetes les plus fiables ; la boite du relais est exclue."""
    found = []
    for name in CANDIDATE_HEADERS:
        for _, addr in email.utils.getaddresses(msg.get_all(name, [])):
            addr = addr.strip().lower()
            if addr.endswith("@" + domain) and addr != own_mailbox and addr not in found:
                found.append(addr)
        if found and name in ("X-Original-To", "Delivered-To", "Envelope-To", "X-Envelope-To", "X-Forwarded-To"):
            break  # un en-tete d'enveloppe suffit ; To et Cc ne servent qu'a defaut
    return found


def envelope_sender(msg):
    rp = msg.get("Return-Path", "").strip()
    addr = email.utils.parseaddr(rp)[1]
    return addr or "<>"


def deliver(raw, msg, cfg):
    rcpts = recipients(msg, cfg["domain"], cfg["user"].lower())
    if not rcpts:
        return "sans-destinataire"
    with smtplib.SMTP(cfg["handler_host"], cfg["handler_port"], timeout=60) as s:
        s.sendmail(envelope_sender(msg) if envelope_sender(msg) != "<>" else "", rcpts, raw)
    return "remis"


def cycle(cfg):
    imap = imaplib.IMAP4_SSL(cfg["imap_host"], 993)
    try:
        imap.login(cfg["user"], cfg["password"])
        imap.create(DONE_FOLDER)  # sans effet si le dossier existe
        imap.select("INBOX")
        typ, data = imap.uid("SEARCH", None, "ALL")
        for uid in data[0].split():
            typ, parts = imap.uid("FETCH", uid, "(BODY.PEEK[])")
            raw = next(p[1] for p in parts if isinstance(p, tuple))
            msg = email.message_from_bytes(raw)
            try:
                outcome = deliver(raw, msg, cfg)
            except (smtplib.SMTPException, OSError) as exc:
                log("echec", uid=uid.decode(), erreur=type(exc).__name__)
                continue  # le message reste dans la boite : nouvel essai au prochain tour
            log("traite", uid=uid.decode(), resultat=outcome)
            imap.uid("COPY", uid, DONE_FOLDER)
            imap.uid("STORE", uid, "+FLAGS", "(\\Deleted)")
        imap.expunge()
        with open(HEARTBEAT, "w", encoding="utf-8") as fh:  # lu par la sonde : un tour reussi
            fh.write(str(int(time.time())))
    finally:
        try:
            imap.logout()
        except Exception:
            pass


def main():
    cfg = {
        "imap_host": os.environ["IMAP_HOST"],
        "user": os.environ["IMAP_USER"],
        "password": os.environ["IMAP_PASSWORD"],
        "handler_host": os.environ.get("HANDLER_HOST", "simplelogin-email-handler"),
        "handler_port": int(os.environ.get("HANDLER_PORT", "20381")),
        "domain": os.environ.get("ALIAS_DOMAIN", "al.smadja.dev"),
    }
    poll = int(os.environ.get("POLL_SECONDS", "30"))
    while True:
        try:
            cycle(cfg)
        except (imaplib.IMAP4.error, OSError) as exc:
            log("imap-echec", erreur=type(exc).__name__)
        time.sleep(poll)


if __name__ == "__main__":
    sys.exit(main())
