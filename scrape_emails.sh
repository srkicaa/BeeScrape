#!/bin/bash
# Usage: ./scrape_emails.sh domains.csv
#
# Pipeline:
#   Step 1: Scrape homepages (1 credit each) — extract all links + mailto links
#   Step 2: Discover contact pages from links, add locale-prefix fallbacks
#   Step 3: Scrape contact pages (1 credit each) — CSS extract mailto/CF/text
#   Step 4: Local extraction: regex, Cloudflare decode, TYPO3 decode, obfuscation
#   Step 5: Filter false positives, deduplicate, output CSV

set -uo pipefail
cd "$(dirname "$0")"
source venv/bin/activate

INPUT="${1:-domains.csv}"
export SCRAPER_INPUT="$INPUT"
OUTPUT="results_emails.csv"

# Clean up previous runs
rm -f raw_homepage.csv raw_contact.csv contact_urls.csv

# --- STEP 1: Scrape homepages ---
echo "=== Step 1: Scanning homepages ==="

TEMP_HP=$(mktemp --suffix=.csv)
echo "url" > "$TEMP_HP"
while IFS=, read -r domain || [ -n "$domain" ]; do
    domain=$(echo "$domain" | sed 's|https\?://||' | xargs)
    [ -z "$domain" ] && continue
    [ "$domain" = "domain" ] && continue
    echo "https://${domain}" >> "$TEMP_HP"
done < "$INPUT"

HP_COUNT=$(tail -n +2 "$TEMP_HP" | wc -l)
echo "Scanning $HP_COUNT homepages (1 credit each)..."

scrapingbee scrape \
    --input-file "$TEMP_HP" \
    --input-column url \
    --render-js false \
    --extract-rules '{"links": {"selector": "a", "type": "list", "output": "@href"}, "mailto_links": {"selector": "a[href^=\"mailto:\"]", "type": "list", "output": "@href"}, "mailto_text": {"selector": "a[href^=\"mailto:\"]", "type": "list"}, "cf_emails": {"selector": "span.__cf_email__", "type": "list", "output": "@data-cfemail"}, "typo3_emails": {"selector": "a[data-mailto-token]", "type": "list", "output": "@data-mailto-token"}, "typo3_vectors": {"selector": "a[data-mailto-token]", "type": "list", "output": "@data-mailto-vector"}, "page_text": "body"}' \
    --output-format csv \
    --output-file raw_homepage.csv || true

rm "$TEMP_HP"

# --- STEP 2: Discover contact pages + extract homepage emails ---
echo ""
echo "=== Step 2: Discovering contact pages ==="

python3 - <<'PYTHON_DISCOVER'
import csv
import json
import re
import sys
from urllib.parse import urljoin

csv.field_size_limit(sys.maxsize)

CONTACT_PATTERNS = re.compile(
    r'(impressum|imprint|kontakt|contact|about-us|ueber-uns|about|team|legal|werbung|advertis)',
    re.IGNORECASE
)

contact_urls = []
seen = set()
homepage_emails = {}  # domain -> set of emails found on homepage

EMAIL_REGEX = re.compile(r'[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}')

# Obfuscation: matches user (at) domain.tld, user [at] domain.tld, user -at- domain.tld, user (@) domain.tld
AT_PATTERN = re.compile(
    r'([a-zA-Z0-9._%+\-]+)\s*(?:\(at\)|\[at\]|-at-|\(@\))\s*([a-zA-Z0-9.\-]+\.[a-zA-Z]{2,})',
    re.IGNORECASE
)

def decode_cf_email(encoded):
    try:
        r = int(encoded[:2], 16)
        return ''.join(chr(int(encoded[i:i+2], 16) ^ r) for i in range(2, len(encoded), 2))
    except (ValueError, IndexError):
        return None

def decode_typo3_email(token, vector):
    """Decode TYPO3 Caesar cipher mailto obfuscation."""
    try:
        vector = int(vector)
        if not token.startswith('ocknvq,') and not token.startswith('mailto'):
            return None
        # Remove the 'ocknvq,' or 'mailto:' prefix (which is 'mailto,' shifted)
        encoded = token
        decoded = []
        for ch in encoded:
            if ch.isalpha():
                base = ord('a') if ch.islower() else ord('A')
                decoded.append(chr((ord(ch) - base - vector) % 26 + base))
            else:
                decoded.append(chr(ord(ch) - vector))
        result = ''.join(decoded)
        # Should now be 'mailto:user@domain'
        if result.startswith('mailto:'):
            return result[7:]
        elif '@' in result:
            return result
        return None
    except (ValueError, TypeError):
        return None

with open("raw_homepage.csv", "r") as f:
    reader = csv.DictReader(f)
    for row in reader:
        homepage = row.get("input", "")
        body = row.get("body", "{}")
        status = row.get("status_code", "")

        if status != "200":
            continue

        domain = re.sub(r'^https?://', '', homepage).split('/')[0]
        homepage_emails[domain] = set()

        try:
            data = json.loads(body)
            links = data.get("links") or []
        except (json.JSONDecodeError, AttributeError):
            links = []
            data = None

        # Extract emails from homepage mailto links — prefer anchor text over href
        if data:
            hp_mailto_links = data.get("mailto_links") or []
            hp_mailto_text = data.get("mailto_text") or []
            if isinstance(hp_mailto_links, str):
                hp_mailto_links = [hp_mailto_links]
            if isinstance(hp_mailto_text, str):
                hp_mailto_text = [hp_mailto_text]
            for i, link in enumerate(hp_mailto_links):
                href_email = link.replace("mailto:", "").split("?")[0].strip()
                if i < len(hp_mailto_text):
                    text = hp_mailto_text[i].strip()
                    if '@' in text and re.match(r'[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}$', text):
                        homepage_emails[domain].add(text)
                        continue
                if href_email and '@' in href_email:
                    homepage_emails[domain].add(href_email)

            # Decode Cloudflare emails on homepage
            for encoded in (data.get("cf_emails") or []):
                decoded = decode_cf_email(encoded)
                if decoded and '@' in decoded:
                    homepage_emails[domain].add(decoded)

            # Decode TYPO3 emails on homepage
            typo3_tokens = data.get("typo3_emails") or []
            typo3_vectors = data.get("typo3_vectors") or []
            if isinstance(typo3_tokens, str):
                typo3_tokens = [typo3_tokens]
            if isinstance(typo3_vectors, str):
                typo3_vectors = [typo3_vectors]
            for token, vector in zip(typo3_tokens, typo3_vectors):
                decoded = decode_typo3_email(token, vector)
                if decoded and '@' in decoded:
                    homepage_emails[domain].add(decoded)

            # Regex on homepage text
            page_text = data.get("page_text", "")
            for match in EMAIL_REGEX.findall(page_text):
                homepage_emails[domain].add(match)

            # Obfuscation on homepage text
            for m in AT_PATTERN.finditer(page_text):
                homepage_emails[domain].add(f"{m.group(1)}@{m.group(2)}")

        if homepage_emails[domain]:
            print(f"  {domain}: found {len(homepage_emails[domain])} email(s) on homepage")

        # Discover contact page links
        found_for_domain = set()
        for link in links:
            if not isinstance(link, str):
                continue
            full_url = urljoin(homepage + "/", link)
            if CONTACT_PATTERNS.search(full_url):
                full_url = full_url.rstrip('/')
                if full_url not in seen:
                    seen.add(full_url)
                    found_for_domain.add(full_url)
                    contact_urls.append((domain, full_url))

        if found_for_domain:
            print(f"  {domain}: found {len(found_for_domain)} contact page(s)")
            for u in sorted(found_for_domain):
                print(f"    -> {u}")
        else:
            # Fallback: try common paths including locale prefixes
            for path in ["/impressum", "/kontakt", "/contact",
                         "/de/impressum", "/de/kontakt", "/de/contact",
                         "/en/imprint", "/en/contact"]:
                fallback = f"https://{domain}{path}"
                if fallback not in seen:
                    seen.add(fallback)
                    contact_urls.append((domain, fallback))
            print(f"  {domain}: no contact links found, will try common paths + locale prefixes")

# Save homepage emails for merge step
with open("homepage_emails.json", "w") as f:
    json.dump({d: list(e) for d, e in homepage_emails.items()}, f)

# Write contact URLs CSV
with open("contact_urls.csv", "w", newline="") as f:
    writer = csv.writer(f)
    writer.writerow(["url", "source_domain"])
    for domain, url in contact_urls:
        writer.writerow([url, domain])

print(f"\nTotal contact pages to scrape: {len(contact_urls)}")
PYTHON_DISCOVER

CONTACT_COUNT=$(tail -n +2 contact_urls.csv 2>/dev/null | wc -l)
if [ "$CONTACT_COUNT" -eq 0 ]; then
    echo "No contact pages found."
fi

if [ "$CONTACT_COUNT" -gt 0 ]; then
    # --- STEP 3: Scrape contact pages ---
    echo ""
    echo "=== Step 3: Extracting emails from $CONTACT_COUNT contact pages (1 credit each) ==="
    echo "Estimated cost: $((CONTACT_COUNT)) credits"
    echo ""

    scrapingbee scrape \
        --input-file contact_urls.csv \
        --input-column url \
        --render-js false \
        --extract-rules '{"mailto_links": {"selector": "a[href^=\"mailto:\"]", "type": "list", "output": "@href"}, "mailto_text": {"selector": "a[href^=\"mailto:\"]", "type": "list"}, "cf_emails": {"selector": "span.__cf_email__", "type": "list", "output": "@data-cfemail"}, "typo3_emails": {"selector": "a[data-mailto-token]", "type": "list", "output": "@data-mailto-token"}, "typo3_vectors": {"selector": "a[data-mailto-token]", "type": "list", "output": "@data-mailto-vector"}, "page_text": "body"}' \
        --output-format csv \
        --output-file raw_contact.csv || true
fi

# --- STEP 3b: JS-render retry for pages with email hints but no emails ---
echo ""
echo "=== Step 3b: Checking for JS-hidden emails ==="

python3 - <<'PYTHON_JS_RETRY'
import csv
import json
import re
import sys

csv.field_size_limit(sys.maxsize)

EMAIL_REGEX = re.compile(r'[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}')

# Phrases that suggest an email should be nearby
EMAIL_HINTS = re.compile(
    r'(per\s+mail|per\s+e-?mail|e-?mail\s*:|erreichen\s+uns|schreib\s+uns|write\s+to\s+us|email\s+us|get\s+in\s+touch|send\s+us)',
    re.IGNORECASE
)

JUNK_DOMAINS = {
    'example.com', 'example.org', 'example.net', 'test.com', 'test.de',
    'domain.com', 'domain.de', 'email.com', 'sentry.io', 'wixpress.com',
    'w3.org', 'schema.org', 'xmlns.com', 'purl.org', 'ogp.me',
    'apple.com', 'google.com', 'wordpress.org', 'gravatar.com',
    'yoursite.com', 'yourdomain.com', 'placeholder.com',
}

def has_real_email(text):
    for m in EMAIL_REGEX.finditer(text):
        email = m.group().lower()
        domain = email.rsplit('@', 1)[-1]
        if domain not in JUNK_DOMAINS:
            return True
    return False

retry_urls = []

try:
    with open("raw_contact.csv", "r") as f:
        reader = csv.DictReader(f)
        for row in reader:
            url = row.get("input", "")
            status = row.get("status_code", "")
            if status != "200":
                continue
            body = row.get("body", "{}")
            try:
                data = json.loads(body)
            except (json.JSONDecodeError, AttributeError):
                continue

            page_text = data.get("page_text", "")
            mailto_links = data.get("mailto_links") or []
            cf_emails = data.get("cf_emails") or []

            # Page has no emails at all
            if mailto_links or cf_emails:
                continue
            if has_real_email(page_text):
                continue

            # But page text hints that an email should exist
            if EMAIL_HINTS.search(page_text):
                retry_urls.append(url)
                print(f"  Retry (JS): {url}")
except FileNotFoundError:
    pass

# Also check homepage pages with hints but no emails
try:
    with open("raw_homepage.csv", "r") as f:
        reader = csv.DictReader(f)
        for row in reader:
            url = row.get("input", "")
            status = row.get("status_code", "")
            if status != "200":
                continue
            body = row.get("body", "{}")
            try:
                data = json.loads(body)
            except (json.JSONDecodeError, AttributeError):
                continue

            page_text = data.get("page_text", "")
            mailto_links = data.get("mailto_links") or []
            cf_emails = data.get("cf_emails") or []

            if mailto_links or cf_emails:
                continue
            if has_real_email(page_text):
                continue

            if EMAIL_HINTS.search(page_text):
                if url not in retry_urls:
                    retry_urls.append(url)
                    print(f"  Retry (JS): {url}")
except FileNotFoundError:
    pass

if retry_urls:
    with open("js_retry_urls.csv", "w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["url"])
        for url in retry_urls:
            writer.writerow([url])
    print(f"\n{len(retry_urls)} page(s) to re-scrape with JS rendering (5 credits each)")
else:
    print("No JS-hidden email candidates found.")
    # Create empty file so the merge step doesn't break
    open("raw_js_retry.csv", "w").close()
PYTHON_JS_RETRY

JS_RETRY_COUNT=0
if [ -f js_retry_urls.csv ]; then
    JS_RETRY_COUNT=$(tail -n +2 js_retry_urls.csv | wc -l)
fi

if [ "$JS_RETRY_COUNT" -gt 0 ]; then
    echo ""
    scrapingbee scrape \
        --input-file js_retry_urls.csv \
        --input-column url \
        --render-js true \
        --extract-rules '{"mailto_links": {"selector": "a[href^=\"mailto:\"]", "type": "list", "output": "@href"}, "mailto_text": {"selector": "a[href^=\"mailto:\"]", "type": "list"}, "cf_emails": {"selector": "span.__cf_email__", "type": "list", "output": "@data-cfemail"}, "typo3_emails": {"selector": "a[data-mailto-token]", "type": "list", "output": "@data-mailto-token"}, "typo3_vectors": {"selector": "a[data-mailto-token]", "type": "list", "output": "@data-mailto-vector"}, "page_text": "body"}' \
        --output-format csv \
        --output-file raw_js_retry.csv || true
    rm -f js_retry_urls.csv
fi

# --- STEP 4: Extract, filter, deduplicate ---
echo ""
echo "=== Results ==="

python3 - <<'PYTHON_MERGE'
import csv
import json
import os
import re
import sys

csv.field_size_limit(sys.maxsize)

EMAIL_REGEX = re.compile(r'[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}')

# Obfuscation: user (at) domain.tld, user [at] domain.tld, user -at- domain.tld, user (@) domain.tld
AT_PATTERN = re.compile(
    r'([a-zA-Z0-9._%+\-]+)\s*(?:\(at\)|\[at\]|-at-|\(@\))\s*([a-zA-Z0-9.\-]+\.[a-zA-Z]{2,})',
    re.IGNORECASE
)

# --- False positive filters ---

DUMMY_EMAILS = {
    'abc@xyz.com', 'test@test.com', 'test@example.com', 'example@example.com',
    'info@example.com', 'name@example.com', 'email@example.com', 'user@example.com',
    'your@email.com', 'your@email', 'name@domain.com', 'email@domain.com',
    'user@domain.com', 'mail@example.com', 'john@doe.com', 'jane@doe.com',
    'noreply@example.com', 'someone@example.com', 'yourname@example.com',
    'username@example.com', 'sample@email.com', 'demo@demo.com', 'admin@example.com',
}

JUNK_DOMAINS = {
    'example.com', 'example.org', 'example.net', 'test.com', 'test.de',
    'domain.com', 'domain.de', 'email.com', 'sentry.io', 'wixpress.com',
    'w3.org', 'schema.org', 'xmlns.com', 'purl.org', 'ogp.me',
    'apple.com', 'google.com', 'wordpress.org', 'gravatar.com',
    'yoursite.com', 'yourdomain.com', 'placeholder.com',
}

JUNK_EXTENSIONS = {'.png', '.jpg', '.jpeg', '.gif', '.svg', '.webp', '.css', '.js', '.woff', '.woff2', '.ttf', '.eot'}

def is_valid_email(email):
    email_lower = email.lower().strip()
    if len(email_lower) < 5 or '@' not in email_lower:
        return False
    local, domain = email_lower.rsplit('@', 1)
    if email_lower in DUMMY_EMAILS:
        return False
    if domain in JUNK_DOMAINS:
        return False
    if any(email_lower.endswith(ext) for ext in JUNK_EXTENSIONS):
        return False
    if local.count('.') > 3:
        return False
    if re.match(r'^[\d.]+$', local):
        return False
    if len(local) > 64 or len(domain) > 253:
        return False
    tld = domain.rsplit('.', 1)[-1] if '.' in domain else ''
    if len(tld) < 2 or len(tld) > 6:
        return False
    # Domain must have at least one dot
    if '.' not in domain:
        return False
    return True

def normalize_email(email):
    return email.strip().lower()

def decode_cf_email(encoded):
    try:
        r = int(encoded[:2], 16)
        return ''.join(chr(int(encoded[i:i+2], 16) ^ r) for i in range(2, len(encoded), 2))
    except (ValueError, IndexError):
        return None

def decode_typo3_email(token, vector):
    try:
        vector = int(vector)
        decoded = []
        for ch in token:
            if ch.isalpha():
                base = ord('a') if ch.islower() else ord('A')
                decoded.append(chr((ord(ch) - base - vector) % 26 + base))
            else:
                decoded.append(chr(ord(ch) - vector))
        result = ''.join(decoded)
        if result.startswith('mailto:'):
            return result[7:]
        elif '@' in result:
            return result
        return None
    except (ValueError, TypeError):
        return None

def extract_emails_from_row(data, body):
    """Extract all emails from a scraped page using all methods."""
    found = set()

    # 1) mailto: links — extract both href and visible text, prefer text
    if data:
        mailto_links = data.get("mailto_links") or []
        mailto_text = data.get("mailto_text") or []
        if isinstance(mailto_links, str):
            mailto_links = [mailto_links]
        if isinstance(mailto_text, str):
            mailto_text = [mailto_text]
        for i, link in enumerate(mailto_links):
            href_email = link.replace("mailto:", "").split("?")[0].strip()
            # Prefer visible anchor text if it looks like an email
            if i < len(mailto_text):
                text = mailto_text[i].strip()
                if '@' in text and EMAIL_REGEX.match(text):
                    found.add(text)
                    continue
            if href_email:
                found.add(href_email)

        # 2) Cloudflare decode
        cf_emails = data.get("cf_emails") or []
        if isinstance(cf_emails, str):
            cf_emails = [cf_emails]
        for encoded in cf_emails:
            decoded = decode_cf_email(encoded)
            if decoded and '@' in decoded:
                found.add(decoded)

        # 3) TYPO3 Caesar cipher decode
        typo3_tokens = data.get("typo3_emails") or []
        typo3_vectors = data.get("typo3_vectors") or []
        if isinstance(typo3_tokens, str):
            typo3_tokens = [typo3_tokens]
        if isinstance(typo3_vectors, str):
            typo3_vectors = [typo3_vectors]
        for token, vector in zip(typo3_tokens, typo3_vectors):
            decoded = decode_typo3_email(token, vector)
            if decoded and '@' in decoded:
                found.add(decoded)

    # 4) Regex on page text
    page_text = data.get("page_text", "") if data else body
    for match in EMAIL_REGEX.findall(page_text):
        found.add(match)

    # 5) Obfuscation: (at), [at], -at-, (@)
    for m in AT_PATTERN.finditer(page_text):
        found.add(f"{m.group(1)}@{m.group(2)}")

    return found

# --- Load homepage emails ---
emails_by_domain = {}
try:
    with open("homepage_emails.json", "r") as f:
        hp_emails = json.load(f)
    for domain, emails in hp_emails.items():
        emails_by_domain[domain] = set(emails)
        if emails:
            pass  # already reported in step 2
except FileNotFoundError:
    pass

# --- Load URL -> source domain mapping ---
url_to_source = {}
try:
    with open("contact_urls.csv", "r") as f:
        reader = csv.DictReader(f)
        for row in reader:
            url_to_source[row["url"]] = row["source_domain"]
except FileNotFoundError:
    pass

# --- Process contact page results (including JS retry) ---
for csv_file in ["raw_contact.csv", "raw_js_retry.csv"]:
    try:
        with open(csv_file, "r") as f:
            reader = csv.DictReader(f)
            for row in reader:
                url = row.get("input", "")
                body = row.get("body", "{}")
                status = row.get("status_code", "")

                if status != "200":
                    continue

                url_domain = re.sub(r'^https?://', '', url).split('/')[0]
                domain = url_to_source.get(url, url_domain)

                if domain not in emails_by_domain:
                    emails_by_domain[domain] = set()

                try:
                    data = json.loads(body)
                except (json.JSONDecodeError, AttributeError):
                    data = None

                emails_by_domain[domain].update(extract_emails_from_row(data, body))
    except FileNotFoundError:
        pass

# --- Apply filtering and normalization ---
filtered = {}
for domain, raw_emails in emails_by_domain.items():
    clean = set()
    for email in raw_emails:
        normalized = normalize_email(email)
        if is_valid_email(normalized):
            clean.add(normalized)
    filtered[domain] = clean

emails_by_domain = filtered

# Include domains with no results from original input
_input_file = os.environ.get("SCRAPER_INPUT", "domains.csv")
try:
    with open(_input_file, "r") as f:
        reader = csv.DictReader(f)
        for row in reader:
            domain = row.get("domain", "").strip()
            domain = re.sub(r'^https?://', '', domain)
            if domain and domain not in emails_by_domain:
                emails_by_domain[domain] = set()
except FileNotFoundError:
    pass

# --- Output ---
with open("results_emails.csv", "w", newline="") as f:
    writer = csv.writer(f)
    writer.writerow(["domain", "emails"])
    for domain in sorted(emails_by_domain):
        emails = sorted(emails_by_domain[domain])
        writer.writerow([domain, "; ".join(emails) if emails else ""])

found_count = sum(1 for e in emails_by_domain.values() if e)
total_emails = sum(len(e) for e in emails_by_domain.values())

for domain in sorted(emails_by_domain):
    emails = sorted(emails_by_domain[domain])
    status = ", ".join(emails) if emails else "(none found)"
    print(f"  {domain}: {status}")

print(f"\nTotal: {total_emails} emails from {found_count}/{len(emails_by_domain)} domains")
print(f"Saved to results_emails.csv")
PYTHON_MERGE

# Clean up intermediate files
rm -f homepage_emails.json js_retry_urls.csv raw_js_retry.csv
