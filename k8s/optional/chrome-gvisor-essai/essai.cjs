// Témoin : Playwright pilote Chrome sur une page fictive servie en local (127.0.0.1) dans le conteneur.
// Remplit un champ avec un faux identifiant, soumet, relit la page résultat. Aucun réseau, aucun secret.
const http = require("node:http");
const { chromium } = require("playwright");

const FORMULAIRE = `<!doctype html><title>connexion fictive</title>
<form method="post" action="/entrer"><input name="id" autocomplete="username"><button>Entrer</button></form>`;

const serveur = http.createServer((req, res) => {
  if (req.method === "POST") {
    let corps = "";
    req.on("data", (d) => (corps += d));
    req.on("end", () => {
      const id = new URLSearchParams(corps).get("id");
      res.setHeader("content-type", "text/html");
      res.end(`<!doctype html><h1 id="recu">recu:${id}</h1>`);
    });
    return;
  }
  res.setHeader("content-type", "text/html");
  res.end(FORMULAIRE);
});

async function main() {
  await new Promise((ok) => serveur.listen(0, "127.0.0.1", ok));
  const url = `http://127.0.0.1:${serveur.address().port}/`;
  const t0 = Date.now();
  const nav = await chromium.launch({ args: ["--no-sandbox", "--disable-dev-shm-usage"] });
  console.log("CHROME_VERSION=" + nav.version());
  const page = await nav.newPage();
  await page.goto(url);
  await page.fill("input[name=id]", "essai-fictif");
  await page.click("button");
  const texte = await page.textContent("#recu", { timeout: 10000 });
  await page.screenshot({ path: "/tmp/essai.png" });
  await nav.close();
  if (texte !== "recu:essai-fictif") throw new Error("page inattendue : " + texte);
  console.log(`TEMOIN_RENDU=PASS champ_rempli=oui duree_ms=${Date.now() - t0}`);
}

main()
  .catch((e) => { console.log("TEMOIN_RENDU=FAIL"); console.log(String(e && e.stack || e).split("\n").slice(0, 30).join("\n")); process.exitCode = 1; })
  .finally(() => serveur.close());
