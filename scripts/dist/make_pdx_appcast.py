#!/usr/bin/env python3
"""Produce the signed PDX appcast for a ZIP prepared by build_and_package_pdx.sh."""

import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import os
from pathlib import Path
import plistlib
import re
import subprocess
from urllib.parse import quote
import xml.etree.ElementTree as ET
from zipfile import ZipFile


BUNDLE_ID = "com.macparakeet.pdx"
RELEASES = "https://github.com/jnzn/macparakeet/releases"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def sparkle(name):
    return f"{{{SPARKLE_NS}}}{name}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="Signed PDX release ZIP")
    parser.add_argument("tag", help="GitHub release tag, such as v0.9.7-pdx")
    parser.add_argument("output", type=Path, help="Path to write appcast.xml")
    args = parser.parse_args()

    with ZipFile(args.archive) as archive:
        plist = plistlib.loads(archive.read("MacParakeet (PDX Edition).app/Contents/Info.plist"))
    version = plist["CFBundleShortVersionString"]
    build = plist["CFBundleVersion"]
    if plist["CFBundleIdentifier"] != BUNDLE_ID or not plist.get("SURequireSignedFeed"):
        parser.error("The ZIP must contain an updater-enabled PDX release.")
    if not re.fullmatch(r"[0-9]+", build) or args.tag != f"v{version}":
        parser.error("The release tag must match the bundle version and the build number must be numeric.")
    if args.output.suffix != ".xml" or args.output.exists():
        parser.error("Choose a new .xml output file.")

    tool = os.environ.get("SPARKLE_SIGN_UPDATE", "sign_update")
    signer = [tool, "--account", BUNDLE_ID]
    signature = subprocess.check_output([*signer, "-p", str(args.archive)], text=True).strip()
    encoded_tag = quote(args.tag, safe="")
    ET.register_namespace("sparkle", SPARKLE_NS)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "MacParakeet PDX Edition"
    ET.SubElement(channel, "link").text = RELEASES
    ET.SubElement(channel, sparkle("bundleIdentifier")).text = BUNDLE_ID
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = version
    ET.SubElement(item, "link").text = f"{RELEASES}/tag/{encoded_tag}"
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, sparkle("version")).text = build
    ET.SubElement(item, sparkle("shortVersionString")).text = version
    ET.SubElement(item, sparkle("minimumSystemVersion")).text = plist["LSMinimumSystemVersion"]
    ET.SubElement(item, "enclosure", {
        "url": f"{RELEASES}/download/{encoded_tag}/{quote(args.archive.name, safe='')}",
        "length": str(args.archive.stat().st_size),
        "type": "application/octet-stream",
        sparkle("edSignature"): signature,
    })
    ET.indent(rss)
    ET.ElementTree(rss).write(args.output, encoding="UTF-8", xml_declaration=True)
    subprocess.run([*signer, str(args.output)], check=True)
    subprocess.run([*signer, "--verify", str(args.output)], check=True)


if __name__ == "__main__":
    main()
