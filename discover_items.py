#!/usr/bin/env python3
"""Enumerate KOCW kemIds from site listings and print tracker items.

Sources queried:
  1. POST /home/search/majorCourses/lev.do (taxonCode 01..07, pageSize=200)
  2. GET  /home/search/univCoursesAll.do (char_1..char_14, pageSize=100)
  3. GET  /home/search/orgCoursesAll.do (pageSize=100)
  4. Optional: POST /home/kocwStatisticsExcel.do (statType=5) to report
     total catalog row count for coverage comparison.

Usage:
  python3 discover_items.py > items.txt
  python3 discover_items.py --item-type kem-meta > items-meta.txt
"""

import argparse
import json
import re
import sys
import time
import urllib.parse
import urllib.request

UA = 'Mozilla/5.0 (X11; Linux x86_64; rv:148.0) Gecko/20100101 Firefox/148.0'


def fetch(url, data=None, headers=None, timeout=60, retries=3):
    req_headers = {'User-Agent': UA, 'Accept-Encoding': 'identity'}
    if headers:
        req_headers.update(headers)
    body = None
    if data is not None:
        body = urllib.parse.urlencode(data).encode('utf-8')
        req_headers['Content-Type'] = 'application/x-www-form-urlencoded'

    last_err = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, data=body, headers=req_headers)
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read().decode('utf-8', 'replace')
        except Exception as exc:
            last_err = exc
            if attempt < retries - 1:
                time.sleep(2 * (attempt + 1))
    raise last_err


def discover_major(kems, delay):
    for tc in ('01', '02', '03', '04', '05', '06', '07'):
        page = 1
        total = None
        seen = 0
        while True:
            text = fetch(
                'https://www.kocw.net/home/search/majorCourses/lev.do',
                data={
                    'taxonCode': tc,
                    'sortOption': '0',
                    'page': str(page),
                    'pageSize': '200',
                },
                headers={'X-Requested-With': 'XMLHttpRequest'},
            )
            obj = json.loads(text)[0]
            if total is None:
                total = int(obj.get('subjTotalCount') or 0)
            items = obj.get('subjCourseList') or []
            for entry in items:
                kid = entry.get('kemId')
                if kid is not None:
                    kems.add(int(kid))
            seen += len(items)
            if not items or seen >= total:
                break
            page += 1
            if delay > 0:
                time.sleep(delay)
        print(
            'major taxon={}: {}/{} (total unique={})'.format(
                tc, seen, total, len(kems)
            ),
            file=sys.stderr,
        )


def discover_univ(kems, delay):
    for ch in range(1, 15):
        page = 1
        max_page = 1
        while page <= max_page:
            url = (
                'https://www.kocw.net/home/search/univCoursesAll.do'
                '?ud=1&so1=1&so2=2&classId1=char_{}&page={}&pageSize=100'
            ).format(ch, page)
            text = fetch(url)
            if page == 1:
                pages = [int(x) for x in re.findall(r'page=(\d+)', text)]
                max_page = max(pages) if pages else 1
            found = re.findall(r'f_getLectures2\(this,(\d+)', text)
            for kid in found:
                kems.add(int(kid))
            if not found:
                break
            page += 1
            if delay > 0:
                time.sleep(delay)
        print(
            'univ char_{}: {} pages (total unique={})'.format(
                ch, max_page, len(kems)
            ),
            file=sys.stderr,
        )


def discover_org(kems, delay):
    page = 1
    max_page = 1
    while page <= max_page:
        url = (
            'https://www.kocw.net/home/search/orgCoursesAll.do'
            '?od=1&so1=1&so2=2&page={}&pageSize=100'
        ).format(page)
        text = fetch(url)
        if page == 1:
            pages = [int(x) for x in re.findall(r'page=(\d+)', text)]
            max_page = max(pages) if pages else 1
        found = re.findall(r'f_getLectures2\(this,(\d+)', text)
        for kid in found:
            kems.add(int(kid))
        if not found:
            break
        page += 1
        if delay > 0:
            time.sleep(delay)
    print(
        'org: {} pages (total unique={})'.format(max_page, len(kems)),
        file=sys.stderr,
    )


def count_catalog_rows():
    text = fetch(
        'https://www.kocw.net/home/kocwStatisticsExcel.do',
        data={'statType': '5'},
        timeout=90,
    )
    count = 0
    for tr in re.findall(r'<tr[^>]*>(.*?)</tr>', text, re.S | re.I):
        tds = re.findall(r'<td[^>]*>(.*?)</td>', tr, re.S | re.I)
        if len(tds) == 11:
            first = re.sub(r'<[^>]+>', '', tds[0]).strip()
            if first.isdigit():
                count += 1
    return count


def main():
    parser = argparse.ArgumentParser(
        description='Discover KOCW kemIds and output Archive Team tracker items.'
    )
    parser.add_argument(
        '--item-type',
        choices=('kem', 'kem-meta'),
        default='kem',
        help='Item type prefix to emit (default: kem).',
    )
    parser.add_argument(
        '--delay',
        type=float,
        default=0.2,
        help='Delay in seconds between requests (default: 0.2).',
    )
    parser.add_argument(
        '--check-catalog',
        action='store_true',
        help='Also fetch kocwStatisticsExcel.do?statType=5 and log row count.',
    )
    args = parser.parse_args()

    kems = set()
    discover_major(kems, args.delay)
    discover_univ(kems, args.delay)
    discover_org(kems, args.delay)

    if args.check_catalog:
        cat_count = count_catalog_rows()
        print(
            'catalog statType=5 rows: {} (discovered unique kemIds: {})'.format(
                cat_count, len(kems)
            ),
            file=sys.stderr,
        )

    for kid in sorted(kems):
        print('{}:{}'.format(args.item_type, kid))


if __name__ == '__main__':
    main()
