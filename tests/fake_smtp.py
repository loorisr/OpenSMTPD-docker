#!/usr/bin/env python3
"""Fake upstream SMTP server: accepts everything and logs what it receives.

Ports: 25 plain, 465 TLS, 587 STARTTLS. TLS uses the certificate in /certs.
"""
import base64
import os
import socketserver
import ssl
import threading


class Handler(socketserver.StreamRequestHandler):
    def say(self, *lines):
        for i, line in enumerate(lines):
            sep = " " if i == len(lines) - 1 else "-"
            self.wfile.write((line[:3] + sep + line[4:] + "\r\n").encode())
        self.wfile.flush()

    def secure(self):
        self.connection = self.server.context.wrap_socket(self.connection, server_side=True)
        self.rfile = self.connection.makefile("rb")
        self.wfile = self.connection.makefile("wb")

    def log(self, text):
        print(text, flush=True)

    def handle(self):
        try:
            self.session()
        except (OSError, ssl.SSLError) as error:
            self.log(f"ERROR|{error}")

    def session(self):
        mode = self.server.mode
        if mode == "tls":
            self.secure()
        encrypted = mode == "tls"
        in_data = False
        self.say("220 fake ESMTP")
        while True:
            raw = self.rfile.readline()
            if not raw:
                return
            line = raw.decode("utf-8", "replace").rstrip("\r\n")
            if in_data:
                self.log("DATA|" + line)
                if line == ".":
                    in_data = False
                    self.say("250 queued")
                continue
            self.log("CMD|" + line)
            command = line.upper()
            if command.startswith("EHLO"):
                extra = ["250 STARTTLS"] if mode == "starttls" and not encrypted else []
                self.say("250 fake", "250 AUTH PLAIN", *extra, "250 8BITMIME")
            elif command == "STARTTLS":
                self.say("220 go")
                self.secure()
                encrypted = True
            elif command.startswith("AUTH PLAIN"):
                _, user, password = base64.b64decode(line.split(" ", 2)[2]).split(b"\0")
                self.log(f"LOGIN|{mode}|{encrypted}|[{user.decode()}]|[{password.decode()}]")
                self.say("235 ok")
            elif command == "DATA":
                in_data = True
                self.say("354 go")
            elif command == "QUIT":
                self.say("221 bye")
                return
            else:
                self.say("250 ok")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


context = None
if os.path.exists("/certs/cert.pem"):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("/certs/cert.pem", "/certs/key.pem")

for port, mode in ((25, "plain"), (465, "tls"), (587, "starttls")):
    server = Server(("0.0.0.0", port), Handler)
    server.mode, server.context = mode, context
    threading.Thread(target=server.serve_forever).start()
