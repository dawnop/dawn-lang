"""Keep nightly failure summaries and verdicts independent of timing jitter.

Only refusal lines name failed claims. P99 notes can also quote an over-budget
run, but must not enter the summary or trigger another issue comment.
"""

import argparse
import hashlib
from pathlib import Path
import re


FAILED_CLAIM = re.compile(
    r"(?P<identity>[A-Za-z0-9_.-]+\.yml:\d+ \([^)]+\)): "
    r"(?:declares \d+s but ran|claims the floor but ran) "
    r"(?P<seconds>\d+(?:\.\d+)?)s\b"
)


def failed_claims(text):
    claims = {}
    for line in text.splitlines():
        if line.startswith(('note:', 'warning:')):
            continue
        # Older reports prefix refusals with their observation provenance.
        match = FAILED_CLAIM.search(line)
        if match:
            identity = match['identity']
            seconds = float(match['seconds'])
            if identity not in claims or seconds > claims[identity][0]:
                claims[identity] = (seconds, match[0])
    return [(identity, claims[identity][1]) for identity in sorted(claims)]


def verdict(text):
    identities = ''.join(identity + '\n' for identity, _ in failed_claims(text))
    return hashlib.sha256(identities.encode()).hexdigest()[:16]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('claims', 'verdict'))
    parser.add_argument('report', type=Path)
    args = parser.parse_args()
    text = args.report.read_text()
    if args.mode == 'claims':
        for _, line in failed_claims(text):
            print(line)
    else:
        print(verdict(text))


if __name__ == '__main__':
    main()
