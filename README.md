# Email Scraper

Scrapes email addresses from websites using [ScrapingBee](https://www.scrapingbee.com/) CLI. Feed it a CSV of domains, get back a CSV of emails.

## How it works

The scraper uses a two-step approach to minimize API credit usage (1 credit per page, no AI):

```
Step 1: Homepage scan (1 credit/domain)
    ScrapingBee fetches homepage HTML
    CSS selector extracts all <a href> links
    Python filters links matching contact page patterns

Step 2: Contact page scrape (1 credit/page)
    ScrapingBee fetches discovered contact pages
    CSS selectors extract mailto: links and Cloudflare-encoded emails
    Body text returned for local regex extraction

Step 3: Local email extraction (0 credits)
    6 extraction methods run in Python:
    - mailto: link parsing
    - Cloudflare email protection decoding (data-cfemail attribute)
    - TYPO3 Caesar cipher decoding (data-mailto-token/data-mailto-vector)
    - Regex pattern matching on page text
    - Obfuscation: info(at)domain.de, info[at]domain.de, info-at-domain.de, info(@)domain.de
    - Homepage emails extracted too (not just contact pages)

Step 4: Filtering and dedup (0 credits)
    - Case-insensitive deduplication
    - Dummy email filtering (abc@xyz.com, test@example.com, your@email, etc.)
    - Junk domain filtering (example.com, schema.org, w3.org, etc.)
    - File extension false positives (.png, .jpg, .svg, etc.)
    - Numeric/garbage local part filtering
```

### Contact page discovery

The homepage scan looks for links matching these patterns:
- `impressum` / `imprint` (required by law in DACH region)
- `kontakt` / `contact` / `contact-us`
- `about` / `about-us` / `ueber-uns`
- `team` / `legal`
- `werbung` / `advertis` (advertising pages often have unprotected emails)

Cross-domain links are followed (e.g., `cannstatter-zeitung.de` linking to `stuttgarter-zeitung.de/impressum`).

If no contact links are found on the homepage, it falls back to trying:
- `/impressum`, `/kontakt`, `/contact`
- `/de/impressum`, `/de/kontakt`, `/de/contact` (locale prefix)
- `/en/imprint`, `/en/contact`

### Email extraction methods

| Method | What it catches | Example |
|--------|----------------|---------|
| `mailto:` links | Standard email links | `<a href="mailto:info@site.de">` |
| Cloudflare decode | Cloudflare email protection | `data-cfemail="90faf5e2..."` -> `jerome@site.de` |
| TYPO3 decode | TYPO3 CMS Caesar cipher | `data-mailto-token="ocknvq,..."` -> `post@site.de` |
| Regex | Plain text emails | `E-Mail: info@site.de` |
| Obfuscation | `(at)`, `[at]`, `-at-`, `(@)` | `mail [at] site.de` -> `mail@site.de` |

### Credit cost

| Step | Cost per item |
|------|--------------|
| Homepage scan | 1 credit |
| Contact page scrape | 1 credit |
| Email extraction | 0 (local) |

Typical cost: **3-5 credits per domain** (1 homepage + 2-4 contact pages).

With `render_js=false`, only static HTML is fetched. Sites that load emails via JavaScript may be missed.

## Setup

```bash
cd ~/Projects/email-scraper
python3 -m venv venv
source venv/bin/activate
pip install scrapingbee-cli
scrapingbee auth --api-key YOUR_API_KEY
```

## Usage

### Prepare input CSV

Create a CSV file with a `domain` column:

```csv
domain
example.de
another-site.com
some-company.at
```

Domains can be bare (`example.de`) or with protocol (`https://example.de`) - both work.

### Run the scraper

```bash
./scrape_emails.sh domains.csv
```

### Output

Results are saved to `results_emails.csv`:

```csv
domain,emails
example.de,info@example.de; kontakt@example.de
another-site.com,hello@another-site.com
some-company.at,
```

Domains with no emails found have an empty emails column.

### Intermediate files

| File | Purpose |
|------|---------|
| `raw_homepage.csv` | Raw ScrapingBee output from homepage scans |
| `contact_urls.csv` | Discovered contact page URLs with source domain mapping |
| `raw_contact.csv` | Raw ScrapingBee output from contact page scrapes |
| `results_emails.csv` | Final deduplicated results |

## Limitations

- **Contact form only sites**: Some sites only have a contact form with no email address anywhere on the page. Nothing can extract what doesn't exist.
- **JavaScript-rendered emails**: With `render_js=false`, emails loaded via JS won't appear in the HTML. Enable JS rendering (5 credits/page) for these.
- **Image-based emails**: Some sites display email addresses as images. Not extractable via HTML scraping.
- **Heavy obfuscation**: The script handles Cloudflare email protection and `(at)`/`(dot)` patterns, but custom JavaScript obfuscation may not be caught.
- **Cross-domain attribution**: Emails found on linked external domains (e.g., parent company impressum) are attributed back to the input domain.

## API key and credits

- Free tier: 1,000 credits/month
- Check usage: `scrapingbee usage`
- Credits renew monthly on subscription date
- Only successful requests (HTTP 200) and 404s are billed
- 400/401/429/500 errors are not billed
