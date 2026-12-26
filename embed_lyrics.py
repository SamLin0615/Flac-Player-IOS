#!/usr/bin/env python3
import sys
import os
import time
import re
import requests
from bs4 import BeautifulSoup, NavigableString, Tag
from mutagen.flac import FLAC
from urllib.parse import quote_plus

try:
    from playwright.sync_api import sync_playwright
    PLAYWRIGHT_OK = True
except ImportError:
    PLAYWRIGHT_OK = False

# ── Metadata Constants ────────────────────────────────────────────────────────

HEADERS = {
    "User-Agent": (
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    ),
    "Accept-Language": "ja,en-US;q=0.7,en;q=0.3",
    "Referer": "https://utaten.com/",
}

# ── iTunes API: Resolve Japanese Metadata ─────────────────────────────────────

def resolve_japanese_metadata(title: str, artist: str) -> tuple[str, str]:
    """
    Query iTunes JP store for canonical Japanese title/artist.
    Helps find the correct Utaten pages if local tags are romanized.
    """
    # Check if text already contains CJK characters
    cjk = sum(1 for c in title + artist if '\u3000' <= c <= '\u9fff' or '\uff00' <= c <= '\uffef')
    if cjk > 1:
        return title, artist

    try:
        resp = requests.get(
            "https://itunes.apple.com/search",
            params={"term": f"{artist} {title}", "country": "JP", "media": "music", "limit": 5},
            headers={"Accept": "application/json"}, 
            timeout=10,
        )
        results = resp.json().get("results", [])
        if results:
            # Return the first match's track and artist name
            return results[0].get("trackName", title), results[0].get("artistName", artist)
    except Exception as e:
        print(f"  [iTunes] Metadata resolution failed: {e}")
    
    return title, artist

# ── HTML Parsers ──────────────────────────────────────────────────────────────

def parse_utaten_lyrics(element) -> str:
    """
    Recursively parse HTML, converting <ruby> tags to 漢字[かんじ] format.
    """
    text = ""
    for child in element.children:
        if isinstance(child, NavigableString):
            # Utaten injects hidden romaji text in static HTML. 
            # If we see plain text that looks like ASCII-only inside 
            # lyric blocks, it might be noise, but Playwright usually avoids this.
            text += str(child).replace('\r', '')
        elif isinstance(child, Tag):
            if child.name == 'br':
                text += '\n'
            elif child.name == 'ruby':
                rb_text = ""
                rt_text = ""
                # Extract base text (Kanji) and furigana (rt)
                for rc in child.children:
                    if isinstance(rc, NavigableString):
                        rb_text += str(rc).strip()
                    elif rc.name == 'rt':
                        rt_text += rc.get_text().strip()
                    elif rc.name == 'rb' or not rc.name:
                        rb_text += rc.get_text().strip()
                
                if rt_text:
                    text += f"{rb_text}[{rt_text}]"
                else:
                    text += rb_text
            else:
                text += parse_utaten_lyrics(child)
    return text

def strip_utaten_noise(text: str) -> str:
    """
    Utaten injects romaji and extra spaces to hinder scraping.
    This cleans up double spacing and artifacts.
    """
    # Remove redundant whitespace and normalize line breaks
    cleaned = re.sub(r' +', ' ', text)
    cleaned = re.sub(r'\n\s*\n', '\n\n', cleaned)
    return cleaned.strip()

# ── HTTP & Rendering Helpers ──────────────────────────────────────────────────

def _get_static(url: str) -> BeautifulSoup | None:
    """Fetch static HTML via requests."""
    try:
        time.sleep(1.0)  # Rate limiting
        res = requests.get(url, headers=HEADERS, timeout=15)
        res.raise_for_status()
        return BeautifulSoup(res.text, 'html.parser')
    except Exception as e:
        print(f"  [http] Error fetching {url}: {e}")
        return None

def _get_rendered(url: str) -> BeautifulSoup | None:
    """Fetch JS-rendered page via Playwright."""
    if not PLAYWRIGHT_OK:
        return _get_static(url)

    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)
            context = browser.new_context(extra_http_headers=HEADERS)
            page = context.new_page()
            page.goto(url, wait_until="networkidle", timeout=30000)
            
            # Ensure the lyric container is loaded
            page.wait_for_selector('.hiragana', timeout=5000)
            
            content = page.content()
            browser.close()
            return BeautifulSoup(content, 'html.parser')
    except Exception as e:
        print(f"  [playwright] Rendering failed: {e}")
        return _get_static(url)

# ── Scraper Logic ─────────────────────────────────────────────────────────────

def scrape_utaten(title: str, artist: str) -> str | None:
    # 1. Direct URL construction for Artist
    artist_slug = quote_plus(artist)
    artist_url = f"https://utaten.com/artist/lyric/{artist_slug}/"
    
    print(f"  [utaten] Checking: {artist_url}")
    soup = _get_static(artist_url)
    if not soup:
        return None

    # 2. Find song URL in the artist's list
    song_url = None
    title_norm = title.lower().replace(" ", "")
    
    for a in soup.select('a[href*="/lyric/"]'):
        href = a.get('href', '')
        if not re.search(r'/lyric/[a-z0-9]+', href):
            continue
            
        song_title_raw = a.get_text(strip=True)
        # Clean title: "Song Name (Anime Edit)" -> "Song Name"
        song_title_clean = re.sub(r'[\(（].*?[\)）]', '', song_title_raw).strip()
        
        if title_norm in song_title_raw.lower().replace(" ", "") or \
           title_norm in song_title_clean.lower().replace(" ", ""):
            song_url = "https://utaten.com" + href
            break

    if not song_url:
        print(f"  [utaten] Song '{title}' not found for artist '{artist}'.")
        return None

    # 3. Fetch and parse lyrics
    print(f"  [utaten] Fetching lyrics: {song_url}")
    lyric_soup = _get_rendered(song_url)
    if not lyric_soup:
        return None

    lyric_div = lyric_soup.select_one('.hiragana')
    if not lyric_div:
        return None

    raw_lyrics = parse_utaten_lyrics(lyric_div)
    return strip_utaten_noise(raw_lyrics)

# ── Main Flow ─────────────────────────────────────────────────────────────────

def process_file(file_path: str):
    try:
        audio = FLAC(file_path)
        # Extract metadata
        title = audio.get('title', [None])[0]
        artist = audio.get('artist', [None])[0]

        if not title or not artist:
            # Fallback to filename if tags are missing
            title = os.path.splitext(os.path.basename(file_path))[0]
            artist = "Unknown"

        print(f"\n>>> Processing: {artist} - {title}")

        # Resolve Japanese metadata for better matching
        ja_title, ja_artist = resolve_japanese_metadata(title, artist)
        
        lyrics = scrape_utaten(ja_title, ja_artist)
        
        # Fallback to original tags if Japanese resolution didn't help
        if not lyrics and (ja_title != title or ja_artist != artist):
            print(f"  [retry] Trying original tags: {artist} - {title}")
            lyrics = scrape_utaten(title, artist)

        if lyrics:
            audio['lyrics'] = lyrics
            audio.save()
            print("  [success] Lyrics with furigana embedded!")
        else:
            print("  [fail] No lyrics found.")

    except Exception as e:
        print(f"  [error] Could not process {file_path}: {e}")

def main():
    if len(sys.argv) < 2:
        print("Usage: python embed_lyrics.py <file_or_directory>")
        return

    target = sys.argv[1]
    if os.path.isfile(target) and target.lower().endswith('.flac'):
        process_file(target)
    elif os.path.isdir(target):
        for root, _, files in os.walk(target):
            for f in sorted(files):
                if f.lower().endswith('.flac'):
                    process_file(os.path.join(root, f))
    else:
        print("Invalid path or file type.")

if __name__ == "__main__":
    main()