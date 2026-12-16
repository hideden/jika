"""Check links and shared fragment IDs in the static site without network access."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urljoin, urlsplit
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parent
DIST = ROOT / "dist"
SITE = "https://jika.hideden.dev/"
HOST = urlsplit(SITE).hostname
errors = []
links = []
anchors = {}


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.path = path
        anchors[path] = set()
        self.feed((DIST / path).read_text(encoding="utf-8"))
        self.close()

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if "id" in attrs:
            name = attrs["id"]
            if name in anchors[self.path]:
                errors.append(f"{self.path}: duplicate id {name}")
            anchors[self.path].add(name)
        for key in ("href", "src", "data-en-href"):
            if attrs.get(key):
                links.append((self.path, attrs[key]))
        if attrs.get("property") == "og:image":
            links.append((self.path, attrs["content"]))
        for key in ("aria-controls", "aria-labelledby", "data-copy"):
            for name in attrs.get(key, "").split():
                links.append((self.path, "#" + name))


for page in DIST.rglob("*.html"):
    Page(page.relative_to(DIST))

# Language switches keep the current fragment, even inside collapsed sections.
for page, names in anchors.items():
    if page.parts[0] == "en":
        other = Path(*page.parts[1:])
        difference = names ^ anchors.get(other, set())
        if difference:
            errors.append(f"{page}: unmatched ids {sorted(difference)}")

sitemap = Path("sitemap.xml")
for node in ElementTree.parse(DIST / sitemap).iter():
    if node.tag.endswith("}loc"):
        links.append((sitemap, node.text))
    if "href" in node.attrib:
        links.append((sitemap, node.attrib["href"]))

# Release ZIPs are restored separately and need not exist in a fresh checkout.
downloads = {
    Path("downloads") / line.split()[1]
    for line in (ROOT / "downloads.sha256").read_text().splitlines() if line
}
checked = 0
for source, href in links:
    url = urlsplit(urljoin(SITE + source.as_posix(), href))
    if url.hostname != HOST:
        continue
    checked += 1
    path = Path(unquote(url.path).lstrip("/"))
    if url.path.endswith("/"):
        path /= "index.html"
    if path.parts[0] == "downloads":
        if path not in downloads:
            errors.append(f"{source}: unlisted download {href}")
    elif not (DIST / path).is_file():
        errors.append(f"{source}: missing file {href}")
    elif url.fragment:
        if path.suffix == ".svg" and path not in anchors:
            anchors[path] = {el.get("id") for el in ElementTree.parse(DIST / path).iter()}
        if unquote(url.fragment) not in anchors.get(path, set()):
            errors.append(f"{source}: missing fragment {href}")

if errors:
    raise SystemExit("\n".join(sorted(set(errors))))
print(f"Checked {checked} internal references and matching fragment IDs in both languages.")
