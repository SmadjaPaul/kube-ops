// Offline helper: convert an approved Sanity CDN image URL to a predictable PDF format.
export function imageUrl(input, project, dataset, format = "png") {
  if (!/^[a-z0-9]+$/.test(project) || !/^[a-zA-Z0-9_-]+$/.test(dataset)) throw new Error("Invalid Sanity scope");
  if (!["png", "jpg"].includes(format)) throw new Error("Unsupported format");
  const url = new URL(input);
  const parts = url.pathname.split("/");
  if (url.protocol !== "https:" || url.hostname !== "cdn.sanity.io" || url.port ||
      url.username || url.password || parts.length !== 5 ||
      parts[1] !== "images" || parts[2] !== project || parts[3] !== dataset ||
      !/^[a-f0-9]+-\d+x\d+\.[a-z0-9]+$/i.test(parts[4])) {
    throw new Error("Image outside the approved Sanity scope");
  }
  url.search = "";
  url.hash = "";
  url.searchParams.set("w", "800");
  url.searchParams.set("fit", "max");
  url.searchParams.set("fm", format);
  if (format === "jpg") url.searchParams.set("q", "90");
  return url.href;
}
