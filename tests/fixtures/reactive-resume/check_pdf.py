"""Check a local PDF's actual URI annotations and extractable text; no network."""
import argparse
import sys
from pathlib import Path
from pypdf import PdfReader


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pdf", type=Path)
    parser.add_argument("--url", action="append", default=[], help="Expected exact URI; repeat")
    parser.add_argument("--text", action="append", default=[], help="Expected text; repeat")
    args = parser.parse_args()
    reader = PdfReader(args.pdf)
    uris = set()
    for page in reader.pages:
        for ref in page.get("/Annots", []):
            annot = ref.get_object()
            if annot.get("/Subtype") != "/Link":
                continue
            action = annot.get("/A")
            if action is not None:
                action = action.get_object()
                if action.get("/S") == "/URI" and action.get("/URI"):
                    uris.add(str(action["/URI"]))
    text = " ".join(" ".join(page.extract_text() or "" for page in reader.pages).split())
    # Do not print URLs or CV contents into shared logs.
    missing_links = sum(uri not in uris for uri in args.url)
    missing_text = sum(" ".join(s.split()) not in text for s in args.text)
    ok = bool(text) and not missing_links and not missing_text
    print(f"pages={len(reader.pages)} uri_annotations={len(uris)} text_chars={len(text)}")
    print(f"missing_expected_links={missing_links} missing_expected_text={missing_text}")
    print("PDF_CHECK=" + ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
