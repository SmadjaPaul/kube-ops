#!/usr/bin/env python3
"""Gouverneur d'envoi (PRD-236) : relais SMTP local de SimpleLogin vers Migadu, avec file durable et budget par jour.

SimpleLogin remet ses messages ici (POSTFIX_SERVER). Le gouverneur les garde dans PostgreSQL (schema `gouverneur`,
donc dans l'archive R2) et ne les envoie que tant que le budget glissant de 24 h n'est pas atteint. Migadu limite les envois
par jour et par compte (Micro 20, Mini 100) : le budget vaut 70 % de la limite, reglable (RELAY_DAILY_BUDGET).
Le relais est remplacable par configuration : RELAY_HOST, RELAY_PORT, RELAY_USER, RELAY_PASSWORD.
Un message refuse definitivement (5xx) reste en file avec l'etat `rejete`, jamais supprime en silence.

Reglages : DB_URI, RELAY_HOST, RELAY_PORT (587), RELAY_USER, RELAY_PASSWORD, RELAY_DAILY_BUDGET, RELAY_DAILY_LIMIT,
ENVELOPE_FROM (adresse d'enveloppe imposee, par defaut RELAY_USER), LISTEN_PORT (2525).
Le module `psycopg` (v3) vient de l'image SimpleLogin. Aucun secret n'est journalise.
"""
import asyncio
import json
import os
import smtplib
import sys
import time

BACKOFF = (60, 300, 900, 3600, 21600)  # secondes entre deux essais


def log(event, **kw):
    print(json.dumps({"event": event, **kw}, ensure_ascii=False), flush=True)


def budget(limit, ratio=0.7, override=None):
    """Envois permis sur 24 h glissantes."""
    if override:
        return int(override)
    return max(1, int(limit * ratio))


def next_delay(attempts):
    return BACKOFF[min(attempts, len(BACKOFF) - 1)]


def alert_level(sent, limit):
    """`alerte` a 80 % de la limite du plan, `budget` quand le budget propre est atteint."""
    if sent >= int(limit * 0.8):
        return "alerte"
    return "ok"


SCHEMA = """
CREATE SCHEMA IF NOT EXISTS gouverneur;
CREATE TABLE IF NOT EXISTS gouverneur.file (
  id bigserial PRIMARY KEY, recu timestamptz NOT NULL DEFAULT now(), expediteur text NOT NULL,
  destinataires text[] NOT NULL, contenu bytea NOT NULL, essais int NOT NULL DEFAULT 0,
  prochain timestamptz NOT NULL DEFAULT now(), etat text NOT NULL DEFAULT 'attente');
CREATE TABLE IF NOT EXISTS gouverneur.envoyes (envoye timestamptz NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS envoyes_envoye ON gouverneur.envoyes (envoye);
"""


def connect():
    import psycopg  # SimpleLogin 4.85 embarque psycopg v3 (psycopg[binary]), pas psycopg2
    conn = psycopg.connect(os.environ["DB_URI"], autocommit=True)
    return conn


def sent_last_day(cur):
    cur.execute("SELECT count(*) FROM gouverneur.envoyes WHERE envoye > now() - interval '24 hours'")
    return cur.fetchone()[0]


class Reception(asyncio.Protocol):
    """Serveur SMTP minimal : EHLO, MAIL, RCPT, DATA, RSET, NOOP, QUIT. Le message est accepte (250) seulement une fois en base."""

    def __init__(self, conn):
        self.conn, self.buf, self.data_mode = conn, b"", False
        self.mail_from, self.rcpts, self.body = "", [], b""

    def connection_made(self, transport):
        self.t = transport
        self.t.write(b"220 gouverneur ESMTP\r\n")

    def data_received(self, chunk):
        self.buf += chunk
        while True:
            if self.data_mode:
                end = self.buf.find(b"\r\n.\r\n")
                if end < 0:
                    return
                self.body = self.buf[:end + 2]
                self.buf = self.buf[end + 5:]
                self.data_mode = False
                self.store()
                continue
            line_end = self.buf.find(b"\r\n")
            if line_end < 0:
                return
            line, self.buf = self.buf[:line_end].decode("utf-8", "replace"), self.buf[line_end + 2:]
            self.command(line)

    def command(self, line):
        verb = line.split(" ", 1)[0].upper()
        if verb in ("EHLO", "HELO"):
            self.t.write(b"250 gouverneur\r\n")
        elif verb == "MAIL":
            self.mail_from = line.split(":", 1)[1].strip().strip("<>").split(" ")[0].strip("<>")
            self.rcpts = []
            self.t.write(b"250 ok\r\n")
        elif verb == "RCPT":
            self.rcpts.append(line.split(":", 1)[1].strip().split(" ")[0].strip("<>"))
            self.t.write(b"250 ok\r\n")
        elif verb == "DATA":
            if not self.rcpts:
                self.t.write(b"503 RCPT d'abord\r\n")
            else:
                self.data_mode = True
                self.t.write(b"354 fin par <CRLF>.<CRLF>\r\n")
        elif verb in ("RSET", "NOOP"):
            self.rcpts = []
            self.t.write(b"250 ok\r\n")
        elif verb == "QUIT":
            self.t.write(b"221 au revoir\r\n")
            self.t.close()
        else:
            self.t.write(b"502 commande inconnue\r\n")

    def store(self):
        body = self.body.replace(b"\r\n..", b"\r\n.")  # annule le doublement des points
        try:
            with self.conn.cursor() as cur:
                cur.execute("INSERT INTO gouverneur.file (expediteur, destinataires, contenu) VALUES (%s, %s, %s)",
                            (self.mail_from, self.rcpts, body))
            self.t.write(b"250 en file\r\n")
            log("recu", destinataires=len(self.rcpts))
        except Exception as exc:  # pas de 250 sans ligne en base : SimpleLogin reessaie
            log("base-echec", erreur=type(exc).__name__)
            self.t.write(b"451 file indisponible\r\n")
        self.rcpts, self.mail_from = [], ""


_budget_logged = False


def send_one(conn, limit, limit_budget):
    global _budget_logged
    with conn.cursor() as cur:
        used = sent_last_day(cur)
        if used >= limit_budget:
            if not _budget_logged:  # une ligne par passage au budget, pas une toutes les 10 s
                log("budget-atteint", envoyes=used, budget=limit_budget)
                _budget_logged = True
            return False
        _budget_logged = False
        cur.execute("SELECT id, expediteur, destinataires, contenu, essais FROM gouverneur.file "
                    "WHERE etat = 'attente' AND prochain <= now() ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED")
        row = cur.fetchone()
        if not row:
            return False
        mid, sender, rcpts, raw, tries = row
        env_from = os.environ.get("ENVELOPE_FROM") or os.environ["RELAY_USER"]
        def reject(reason):
            cur.execute("UPDATE gouverneur.file SET etat='rejete', essais=essais+1 WHERE id=%s", (mid,))
            log("rejete", id=mid, raison=reason)

        def postpone(reason):
            cur.execute("UPDATE gouverneur.file SET essais=essais+1, prochain=now() + make_interval(secs => %s) WHERE id=%s",
                        (next_delay(tries), mid))
            log("report", id=mid, raison=reason)

        try:
            with smtplib.SMTP(os.environ["RELAY_HOST"], int(os.environ.get("RELAY_PORT", "587")), timeout=60) as s:
                s.starttls()
                s.login(os.environ["RELAY_USER"], os.environ["RELAY_PASSWORD"])
                refused = s.sendmail(env_from, rcpts, bytes(raw))
            if refused:  # une partie des destinataires refusee : le reste est parti, on le note
                log("destinataires-refuses", id=mid, nombre=len(refused))
        except smtplib.SMTPRecipientsRefused:
            reject("tous-destinataires-refuses")
            return True
        except smtplib.SMTPResponseException as exc:
            if 500 <= exc.smtp_code < 600:
                reject(f"smtp-{exc.smtp_code}")
                return True
            postpone(f"smtp-{exc.smtp_code}")  # 4xx : temporaire, avec attente
            return False
        except (smtplib.SMTPException, OSError) as exc:
            postpone(type(exc).__name__)
            return False
        cur.execute("INSERT INTO gouverneur.envoyes DEFAULT VALUES")
        cur.execute("DELETE FROM gouverneur.file WHERE id=%s", (mid,))
        used += 1
        log("envoye", id=mid, envoyes_24h=used, budget=limit_budget, limite=limit, niveau=alert_level(used, limit))
        return True


async def sender_loop(conn, limit, limit_budget):
    while True:
        try:
            worked = await asyncio.get_running_loop().run_in_executor(None, send_one, conn, limit, limit_budget)
        except Exception as exc:
            log("envoi-echec", erreur=type(exc).__name__)
            worked = False
        await asyncio.sleep(1 if worked else 10)


async def main():
    conn = connect()
    with conn.cursor() as cur:
        cur.execute(SCHEMA)
    limit = int(os.environ.get("RELAY_DAILY_LIMIT", "20"))
    limit_budget = budget(limit, override=os.environ.get("RELAY_DAILY_BUDGET"))
    loop = asyncio.get_running_loop()
    server = await loop.create_server(lambda: Reception(conn), "0.0.0.0", int(os.environ.get("LISTEN_PORT", "2525")))
    log("demarre", limite=limit, budget=limit_budget)
    await asyncio.gather(server.serve_forever(), sender_loop(conn, limit, limit_budget))


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
