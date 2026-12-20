"""Tests of the head of the website pages in site/ and of site/sitemap.xml. Standard
library only:

    python3 -I -m unittest discover -s Tools/ci -p 'test_*.py' -v

docs/website.md says what the head of a page holds. These tests read the real pages and
fail when the copies of a title, a description or an address drift apart, when a page or
the sitemap misses an alternate link, or when a page loads something from another server.
"""

import json
import unittest
import xml.etree.ElementTree as ElementTree
from html.parser import HTMLParser
from pathlib import Path

SITE = Path(__file__).resolve().parents[2] / "site"
ADDRESS = "https://db-ol.github.io/Orra/"

# Each page: its file in site/, its address, its hreflang, its lang and its og:locale.
PAGES = [
    ("index.html", ADDRESS, "en", "en", "en_US"),
    ("zh/index.html", ADDRESS + "zh/", "zh-Hans", "zh-Hans", "zh_CN"),
    ("ja/index.html", ADDRESS + "ja/", "ja", "ja", "ja_JP"),
    ("es/index.html", ADDRESS + "es/", "es", "es-419", "es_LA"),
]
ALTERNATES = {hreflang: address for _, address, hreflang, _, _ in PAGES}
ALTERNATES["x-default"] = ADDRESS

# What a page loads when it opens: its style sheets, icons, scripts, images and media.
LOADING_LINKS = {"stylesheet", "icon", "apple-touch-icon", "preload", "modulepreload", "manifest"}
LOADING_TAGS = {"script", "img", "source", "video", "audio", "iframe", "embed", "object"}


class Page(HTMLParser):
    def __init__(self, file):
        super().__init__(convert_charrefs=True)
        self.lang = None
        self.title = ""
        self.meta = {}
        self.canonical = None
        self.alternates = {}
        self.loaded = []
        self.data = []
        self.inside = None
        self.feed((SITE / file).read_text(encoding="utf-8"))
        self.close()

    def handle_starttag(self, tag, attributes):
        attribute = dict(attributes)
        if tag == "html":
            self.lang = attribute.get("lang")
        elif tag == "title":
            self.inside = "title"
        elif tag == "meta":
            name = attribute.get("name") or attribute.get("property")
            if name:
                self.meta.setdefault(name, []).append(attribute.get("content"))
        elif tag == "link":
            relation = attribute.get("rel", "")
            if relation == "canonical":
                self.canonical = attribute.get("href")
            elif relation == "alternate":
                self.alternates[attribute.get("hreflang")] = attribute.get("href")
            elif relation in LOADING_LINKS:
                self.loaded.append(attribute.get("href"))
        elif tag == "script" and attribute.get("type") == "application/ld+json":
            self.inside = "data"
            self.data.append("")
        if tag in LOADING_TAGS:
            for name in ("src", "srcset", "data", "poster"):
                if attribute.get(name):
                    self.loaded.append(attribute[name])

    def handle_endtag(self, tag):
        if tag in ("title", "script"):
            self.inside = None

    def handle_data(self, text):
        if self.inside == "title":
            self.title += text
        elif self.inside == "data":
            self.data[-1] += text

    def one(self, name):
        values = self.meta.get(name, [])
        assert len(values) == 1, f"{name} appears {len(values)} times"
        return values[0]


class SiteHeadTests(unittest.TestCase):
    def test_pages_are_the_folders_of_site(self):
        found = sorted(str(file.relative_to(SITE)) for file in SITE.rglob("*.html"))
        self.assertEqual(found, sorted(file for file, _, _, _, _ in PAGES))

    def test_head_of_each_page(self):
        for file, address, _, lang, locale in PAGES:
            with self.subTest(page=file):
                page = Page(file)
                self.assertEqual(page.lang, lang)
                self.assertEqual(page.canonical, address)
                self.assertEqual(page.alternates, ALTERNATES)
                self.assertTrue(page.title.startswith("Orra"))
                description = page.one("description")
                self.assertTrue(description)
                self.assertEqual(page.one("og:title"), page.title)
                self.assertEqual(page.one("og:description"), description)
                self.assertEqual(page.one("og:url"), address)
                self.assertEqual(page.one("og:locale"), locale)
                self.assertEqual(page.one("og:type"), "website")
                self.assertEqual(page.one("twitter:card"), "summary")
                self.assertTrue(page.one("og:image:alt"))

    def test_shared_image_is_a_file_of_the_site(self):
        for file, _, _, _, _ in PAGES:
            with self.subTest(page=file):
                image = Page(file).one("og:image")
                self.assertTrue(image.startswith(ADDRESS), image)
                self.assertTrue((SITE / image[len(ADDRESS):]).is_file(), image)

    def test_data_block_of_each_page(self):
        for file, address, _, lang, _ in PAGES:
            with self.subTest(page=file):
                page = Page(file)
                self.assertEqual(len(page.data), 1)
                data = json.loads(page.data[0])
                self.assertEqual(data["@type"], "SoftwareApplication")
                self.assertEqual(data["name"], "Orra")
                self.assertEqual(data["description"], page.one("description"))
                self.assertEqual(data["url"], address)
                self.assertEqual(data["inLanguage"], lang)
                self.assertEqual(data["image"], page.one("og:image"))
                self.assertEqual(data["offers"]["price"], "0")
                # Nothing to keep up to date at a release, and no made up numbers.
                for name in ("softwareVersion", "aggregateRating", "review"):
                    self.assertNotIn(name, data)

    def test_pages_load_nothing_from_another_server(self):
        for file, _, _, _, _ in PAGES:
            with self.subTest(page=file):
                for address in Page(file).loaded:
                    self.assertNotRegex(address, r"^\s*([a-zA-Z][a-zA-Z0-9+.-]*:|//)")
                    target = (SITE / file).parent / address.split("#")[0].split("?")[0]
                    self.assertTrue(target.is_file(), f"{address} is no file of the site")

    def test_sitemap_lists_each_page_with_its_alternates(self):
        spaces = {
            "map": "http://www.sitemaps.org/schemas/sitemap/0.9",
            "xhtml": "http://www.w3.org/1999/xhtml",
        }
        root = ElementTree.parse(SITE / "sitemap.xml").getroot()
        entries = {}
        for entry in root.findall("map:url", spaces):
            links = entry.findall("xhtml:link", spaces)
            self.assertTrue(all(link.get("rel") == "alternate" for link in links))
            entries[entry.find("map:loc", spaces).text] = {
                link.get("hreflang"): link.get("href") for link in links
            }
        self.assertEqual(sorted(entries), sorted(address for _, address, _, _, _ in PAGES))
        for address, alternates in entries.items():
            with self.subTest(page=address):
                self.assertEqual(alternates, ALTERNATES)


if __name__ == "__main__":
    unittest.main()
