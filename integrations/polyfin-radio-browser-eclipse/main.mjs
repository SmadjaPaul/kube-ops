// Point d'entrée : lance le service. Séparé de server.mjs, car monté depuis une ConfigMap
// (lien symbolique), la garde « import.meta.url === argv[1] » est fausse et le processus sortait sans rien faire.
import { createServer } from "node:http";
import { createHandler, createService } from "./server.mjs";

const port = Number(process.env.PORT ?? 8080);
createServer(createHandler(createService({ log: (l) => console.log(l) }))).listen(port, () => console.log(`radios :${port}`));
