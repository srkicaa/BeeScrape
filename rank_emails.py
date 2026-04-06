"""
Rank scraped emails by contact quality.
Reads raw_contact.csv + raw_homepage.csv and produces ranked_emails.csv
with emails sorted best-first per domain.
"""
import csv
import json
import os
import re
import sys

csv.field_size_limit(sys.maxsize)

EMAIL_REGEX = re.compile(r'[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}')

# --- Email prefix scoring ---
# Higher = better contact target

PRIMARY_PREFIXES = {
    'info': 90, 'contact': 90, 'hello': 85, 'hallo': 85, 'mail': 85,
    'kontakt': 90, 'redaktion': 85, 'editorial': 80, 'editor': 80,
    'news': 75, 'citydesk': 75, 'newsroom': 75,
}

SALES_PREFIXES = {
    'sales': 70, 'advertising': 70, 'ads': 65, 'adsales': 65,
    'marketing': 65, 'vertrieb': 65, 'werbung': 65,
}

LOW_VALUE_PREFIXES = {
    'obituaries': 10, 'obits': 10, 'classifieds': 15, 'classads': 15,
    'legals': 15, 'circulation': 20, 'delivery': 20, 'subs': 20,
    'community': 25, 'churchpage': 10, 'announce': 20,
    'datebook': 20, 'celebrations': 20, 'lifestyles': 25, 'life': 25,
    'sports': 30, 'letters': 30, 'opinions': 30, 'recruitment': 30,
    'readerservices': 25, 'breakingnews': 30,
}

# Page type scoring
PAGE_SCORES = {
    'contact': 20, 'kontakt': 20, 'about': 15, 'ueber-uns': 15,
    'impressum': 15, 'imprint': 15, 'advertise': 10, 'werbung': 10,
}

# Title/role keywords that boost a named email's score
ROLE_KEYWORDS = [
    ('publisher', 30), ('editor-in-chief', 28), ('editor in chief', 28),
    ('chefredakteur', 28), ('managing editor', 25), ('general manager', 25),
    ('geschäftsführer', 25), ('herausgeber', 25),
    ('editor', 20), ('redakteur', 20),
    ('director', 18), ('manager', 15), ('leiter', 15),
    ('advertising director', 22), ('sales manager', 20),
    ('publisher/editor', 28), ('owner', 25),
]


def score_prefix(local_part):
    """Score based on the email prefix (local part)."""
    lp = local_part.lower()
    if lp in PRIMARY_PREFIXES:
        return PRIMARY_PREFIXES[lp]
    if lp in SALES_PREFIXES:
        return SALES_PREFIXES[lp]
    if lp in LOW_VALUE_PREFIXES:
        return LOW_VALUE_PREFIXES[lp]
    # Named person email (e.g. jsmith@, john.smith@) — moderate score
    if re.match(r'^[a-z]{2,}$', lp) or re.match(r'^[a-z]+\.[a-z]+$', lp):
        return 50
    # Other patterns
    return 40


def score_page(url):
    """Score based on what type of page the email was found on."""
    url_lower = url.lower()
    for pattern, score in PAGE_SCORES.items():
        if pattern in url_lower:
            return score
    return 5  # random page


def score_context(email, page_text, url):
    """Score based on surrounding text context."""
    if not page_text:
        return 0

    local_part = email.split('@')[0].lower()
    bonus = 0

    # Find the email (or close match) in the text and look at surrounding context
    # Search for the local part name near role keywords
    text_lower = page_text.lower()
    email_lower = email.lower()

    # Find position of email in text
    pos = text_lower.find(email_lower)
    if pos == -1:
        # Try just local part
        pos = text_lower.find(local_part)

    if pos >= 0:
        # Get surrounding context (500 chars before)
        start = max(0, pos - 500)
        context = text_lower[start:pos + len(email_lower) + 100]

        for keyword, points in ROLE_KEYWORDS:
            if keyword in context:
                bonus = max(bonus, points)
                break

    return bonus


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


AT_PATTERN = re.compile(
    r'([a-zA-Z0-9._%+\-]+)\s*(?:\(at\)|\[at\]|-at-|\(@\))\s*([a-zA-Z0-9.\-]+\.[a-zA-Z]{2,})',
    re.IGNORECASE
)

# --- Filtering (same as scrape_emails.sh) ---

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
    if '.' not in domain:
        return False
    return True


def extract_emails_from_page(data, body, url):
    """Extract emails with their page context for scoring."""
    found = []  # list of (email, url, page_text)

    page_text = data.get("page_text", "") if data else body

    if data:
        # mailto links — prefer anchor text
        mailto_links = data.get("mailto_links") or []
        mailto_text = data.get("mailto_text") or []
        if isinstance(mailto_links, str):
            mailto_links = [mailto_links]
        if isinstance(mailto_text, str):
            mailto_text = [mailto_text]
        for i, link in enumerate(mailto_links):
            href_email = link.replace("mailto:", "").split("?")[0].strip()
            if i < len(mailto_text):
                text = mailto_text[i].strip()
                if '@' in text and EMAIL_REGEX.match(text):
                    found.append((text, url, page_text))
                    continue
            if href_email:
                found.append((href_email, url, page_text))

        # Cloudflare
        for encoded in (data.get("cf_emails") or []):
            decoded = decode_cf_email(encoded)
            if decoded and '@' in decoded:
                found.append((decoded, url, page_text))

        # TYPO3
        typo3_tokens = data.get("typo3_emails") or []
        typo3_vectors = data.get("typo3_vectors") or []
        if isinstance(typo3_tokens, str):
            typo3_tokens = [typo3_tokens]
        if isinstance(typo3_vectors, str):
            typo3_vectors = [typo3_vectors]
        for token, vector in zip(typo3_tokens, typo3_vectors):
            decoded = decode_typo3_email(token, vector)
            if decoded and '@' in decoded:
                found.append((decoded, url, page_text))

    # Regex
    for match in EMAIL_REGEX.findall(page_text):
        found.append((match, url, page_text))

    # Obfuscation
    for m in AT_PATTERN.finditer(page_text):
        found.append((f"{m.group(1)}@{m.group(2)}", url, page_text))

    return found


# --- Main ---

# Load URL -> source domain mapping
url_to_source = {}
try:
    with open("contact_urls.csv", "r") as f:
        reader = csv.DictReader(f)
        for row in reader:
            url_to_source[row["url"]] = row["source_domain"]
except FileNotFoundError:
    pass

# Collect all emails with context: {domain: [(email, score, reason)]}
domain_emails = {}

# Process homepage results
try:
    with open("raw_homepage.csv", "r") as f:
        reader = csv.DictReader(f)
        for row in reader:
            url = row.get("input", "")
            body = row.get("body", "{}")
            status = row.get("status_code", "")
            if status != "200":
                continue
            domain = re.sub(r'^https?://', '', url).split('/')[0]
            try:
                data = json.loads(body)
            except (json.JSONDecodeError, AttributeError):
                data = None
            for email, page_url, page_text in extract_emails_from_page(data, body, url):
                email_lower = email.lower().strip()
                if not is_valid_email(email_lower):
                    continue
                if domain not in domain_emails:
                    domain_emails[domain] = {}
                if email_lower not in domain_emails[domain]:
                    local = email_lower.split('@')[0]
                    prefix_score = score_prefix(local)
                    page_score = score_page(page_url)
                    ctx_score = score_context(email_lower, page_text, page_url)
                    total = prefix_score + page_score + ctx_score
                    domain_emails[domain][email_lower] = total
except FileNotFoundError:
    pass

# Process contact page results
try:
    with open("raw_contact.csv", "r") as f:
        reader = csv.DictReader(f)
        for row in reader:
            url = row.get("input", "")
            body = row.get("body", "{}")
            status = row.get("status_code", "")
            if status != "200":
                continue
            url_domain = re.sub(r'^https?://', '', url).split('/')[0]
            domain = url_to_source.get(url, url_domain)
            try:
                data = json.loads(body)
            except (json.JSONDecodeError, AttributeError):
                data = None
            for email, page_url, page_text in extract_emails_from_page(data, body, url):
                email_lower = email.lower().strip()
                if not is_valid_email(email_lower):
                    continue
                if domain not in domain_emails:
                    domain_emails[domain] = {}
                if email_lower not in domain_emails[domain]:
                    local = email_lower.split('@')[0]
                    prefix_score = score_prefix(local)
                    page_score = score_page(page_url)
                    ctx_score = score_context(email_lower, page_text, page_url)
                    total = prefix_score + page_score + ctx_score
                    domain_emails[domain][email_lower] = total
                else:
                    # Update score if this page gives a higher score
                    local = email_lower.split('@')[0]
                    prefix_score = score_prefix(local)
                    page_score = score_page(page_url)
                    ctx_score = score_context(email_lower, page_text, page_url)
                    total = prefix_score + page_score + ctx_score
                    domain_emails[domain][email_lower] = max(domain_emails[domain][email_lower], total)
except FileNotFoundError:
    pass

# Sort emails per domain by score (highest first)
ranked = {}
for domain, emails in domain_emails.items():
    sorted_emails = sorted(emails.items(), key=lambda x: -x[1])
    ranked[domain] = sorted_emails

# Output
max_emails = max((len(v) for v in ranked.values()), default=0)

with open("ranked_emails.csv", "w", newline="") as f:
    writer = csv.writer(f)
    header = ["domain", "best_email", "best_score"]
    for i in range(max_emails):
        header.extend([f"email_{i+1}", f"score_{i+1}"])
    writer.writerow(header)

    for domain in sorted(ranked):
        emails = ranked[domain]
        if not emails:
            continue
        best_email, best_score = emails[0]
        row = [domain, best_email, best_score]
        for email, score in emails:
            row.extend([email, score])
        writer.writerow(row)

# Print summary
print(f"\n{'Domain':<35} {'Best Email':<40} {'Score':>5}  Reason")
print("-" * 100)
for domain in sorted(ranked):
    emails = ranked[domain]
    if not emails:
        continue
    best, score = emails[0]
    local = best.split('@')[0]
    if local in PRIMARY_PREFIXES:
        reason = "primary contact"
    elif local in SALES_PREFIXES:
        reason = "sales/advertising"
    elif local in LOW_VALUE_PREFIXES:
        reason = "low-value dept"
    else:
        reason = "staff/person"
    print(f"  {domain:<33} {best:<40} {score:>5}  {reason}")

print(f"\nRanked {sum(len(v) for v in ranked.values())} emails across {len(ranked)} domains")
print(f"Saved to ranked_emails.csv")
