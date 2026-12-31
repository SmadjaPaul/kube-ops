// Témoin : pilote Chrome par le protocole DevTools (CDP) sur une page fictive servie en local
// (127.0.0.1) dans le conteneur. Remplit un champ avec un faux identifiant, soumet, relit la page.
// Aucun module npm : l'image n'embarque que les navigateurs. Aucun réseau, aucun secret.
const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");
const { spawn } = require("node:child_process");

const FORMULAIRE = `<!doctype html><title>connexion fictive</title>
<form method="post" action="/entrer"><input name="id" autocomplete="username"><button>Entrer</button></form>`;

const serveur = http.createServer((req, res) => {
  res.setHeader("content-type", "text/html");
  if (req.method === "POST") {
    let corps = "";
    req.on("data", (d) => (corps += d));
    req.on("end", () => {
      // Valeur renvoyée dans la page : échappée pour ne jamais interpréter du HTML.
      const id = String(new URLSearchParams(corps).get("id")).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
      res.end("<!doctype html><h1 id=\"recu\">recu:" + id + "</h1>");
    });
    return;
  }
  res.end(FORMULAIRE);
});

function trouverChrome() {
  if (process.env.CHROME_BIN) return process.env.CHROME_BIN;
  const racine = "/ms-playwright";
  for (const d of fs.readdirSync(racine).filter((n) => n.startsWith("chromium-")).sort()) {
    for (const s of fs.readdirSync(path.join(racine, d))) {
      const c = path.join(racine, d, s, "chrome");
      if (fs.existsSync(c)) return c;
    }
  }
  throw new Error("binaire Chrome absent de /ms-playwright");
}

const pause = (ms) => new Promise((ok) => setTimeout(ok, ms));
async function jusqua(test, delai, quoi) {
  const fin = Date.now() + delai;
  for (;;) {
    const v = await test();
    if (v) return v;
    if (Date.now() > fin) throw new Error("délai dépassé : " + quoi);
    await pause(100);
  }
}

async function main() {
  await new Promise((ok) => serveur.listen(0, "127.0.0.1", ok));
  const url = `http://127.0.0.1:${serveur.address().port}/`;
  const profil = fs.mkdtempSync("/tmp/profil-");
  const bin = trouverChrome();
  const t0 = Date.now();
  const chrome = spawn(bin, ["--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage",
    "--no-first-run", `--user-data-dir=${profil}`, "--remote-debugging-port=0", "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
  let erreurs = "";
  chrome.stderr.on("data", (d) => (erreurs += d));
  let sorti = null;
  chrome.on("exit", (code, signal) => (sorti = { code, signal }));
  try {
    const port = await jusqua(() => {
      if (sorti) throw new Error(`Chrome a quitté (code=${sorti.code} signal=${sorti.signal})`);
      try { return fs.readFileSync(path.join(profil, "DevToolsActivePort"), "utf8").split("\n")[0]; } catch { return null; }
    }, 20000, "DevToolsActivePort");
    console.log("CHROME_BIN=" + bin + " port_devtools=ok");
    const cible = await jusqua(async () => {
      try {
        const l = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
        return l.find((t) => t.type === "page");
      } catch { return null; }
    }, 20000, "cible page");
    const ws = new WebSocket(cible.webSocketDebuggerUrl);
    await new Promise((ok, ko) => { ws.onopen = ok; ws.onerror = () => ko(new Error("websocket CDP")); });
    let n = 0; const attente = new Map();
    ws.onmessage = (m) => { const r = JSON.parse(m.data); if (r.id && attente.has(r.id)) { attente.get(r.id)(r); attente.delete(r.id); } };
    const cdp = (method, params = {}) => new Promise((ok, ko) => {
      const id = ++n; attente.set(id, (r) => (r.error ? ko(new Error(method + " : " + r.error.message)) : ok(r.result)));
      ws.send(JSON.stringify({ id, method, params }));
    });
    const evalJs = async (expression) => (await cdp("Runtime.evaluate", { expression, returnByValue: true })).result.value;

    console.log("CHROME_VERSION=" + (await cdp("Browser.getVersion")).product);
    await cdp("Page.navigate", { url });
    await jusqua(async () => (await evalJs("!!document.querySelector('input[name=id]')")) === true, 10000, "formulaire");
    await evalJs("document.querySelector('input[name=id]').focus()");
    await cdp("Input.insertText", { text: "essai-fictif" });
    console.log("CHAMP_VALEUR=" + (await evalJs("document.querySelector('input[name=id]').value")));
    await evalJs("document.querySelector('button').click()");
    const recu = await jusqua(async () => evalJs("document.getElementById('recu') && document.getElementById('recu').textContent"), 10000, "page résultat");
    const png = (await cdp("Page.captureScreenshot", { format: "png" })).data;
    console.log("CAPTURE_OCTETS=" + Buffer.from(png, "base64").length);
    ws.close();
    if (recu !== "recu:essai-fictif") throw new Error("page inattendue : " + recu);
    console.log(`TEMOIN_RENDU=PASS champ_rempli=oui duree_ms=${Date.now() - t0}`);
  } catch (e) {
    console.log("TEMOIN_RENDU=FAIL");
    console.log(String((e && e.stack) || e).split("\n").slice(0, 15).join("\n"));
    console.log("--- erreurs de Chrome (30 lignes)\n" + erreurs.split("\n").slice(0, 30).join("\n"));
    process.exitCode = 1;
  } finally {
    chrome.kill("SIGKILL");
    serveur.close();
  }
}
main();
