// Point d'entrée : lance le service. Séparé de server.mjs, car monté depuis une ConfigMap
// (lien symbolique), la garde « import.meta.url === argv[1] » est fausse et le processus sortait sans rien faire.
import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { createHandler, createService } from "./server.mjs";

const shows = JSON.parse(readFileSync(process.env.SHOWS_FILE ?? new URL("./shows.json", import.meta.url), "utf8"));
const port = Number(process.env.PORT ?? 8080);
createServer(createHandler(createService({ shows, log: (l) => console.log(l) }))).listen(port, () => console.log(`podcasts :${port}`));
