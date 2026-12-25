#!/usr/bin/env python3
"""處理待確認的油價（oil_prices_pending.csv）。

用法：
  python3 apply_oil_pending.py data/oil_prices.csv           確認無誤：全部搬進正式資料，狀態改「已確認」
  python3 apply_oil_pending.py data/oil_prices.csv --discard 價格抓錯：全部丟掉

由 issue 觸發時（環境變數 EVENT=issues），只處理 issue 內文（ISSUE_BODY）列出的價格，其餘留在待確認檔；
沒列出就不動資料。手動執行時全部處理。
捨棄的價格記到 oil_prices_discarded.csv，之後不再提出。待確認檔清空才刪除，最後印出一行結果。
"""
import os, re, sys
from update_oil_prices import (discarded_path, fix_next_diff, pending_path, price_diff,
                               price_key, read_rows, write_rows)

# issue 內文的一行，格式同 update_oil_prices.py：「- 中油95 2027-01-04 00:00 36.1（差 +3.4）」
LINE = re.compile(r'^\s*-\s+(中油|台塑|好市多)(92|95|98|柴油) (\d{4}-\d\d-\d\d \d\d:\d\d) (\d+(?:\.\d+)?)(?![\d.])', re.M)


def listed(body, pend):
    """挑出 issue 內文有列的待確認列。"""
    want = {(b, p, ts, float(v)) for b, p, ts, v in LINE.findall(body)}
    return [r for r in pend if (r[0], r[1], r[3], r[2]) in want]


def describe(rows):
    return '、'.join(f'{r[0]}{r[1]} {r[3][:10]} {r[2]}' for r in rows)


def main(path, discard=False, body='', from_issue=False):
    ppath = pending_path(path)
    pend = read_rows(ppath)
    if not pend:
        print('沒有待確認的油價')
        return
    if from_issue and not body.strip():
        print('這張 issue 沒有列出價格，資料沒有變動')
        return
    picked = listed(body, pend) if from_issue else list(pend)
    if not picked:
        print('這個 issue 列出的價格，待確認清單裡都沒有（可能已經處理過，或已改用中油 API 的價格），資料沒有變動。'
              f'目前還有 {len(pend)} 筆待確認；要一次全部處理，請到 Actions 手動執行「油價待確認處理」。')
        return
    rest = [r for r in pend if r not in picked]
    if discard:
        dpath = discarded_path(path)
        gone = read_rows(dpath)
        seen = {price_key(r[0], r[1], r[3], r[2]) for r in gone}
        gone += [r[:6] + ['已捨棄'] for r in picked if price_key(r[0], r[1], r[3], r[2]) not in seen]
        write_rows(dpath, gone)
    else:
        rows = read_rows(path)
        added = []
        for r in sorted(picked, key=lambda r: r[3]):
            if any(x[0] == r[0] and x[1] == r[1] and x[3] == r[3] for x in rows):
                continue
            r[6] = '已確認'
            rows.append(r)
            added.append(r)
        for r in sorted(added, key=lambda r: r[3]):    # 全部放進去後再算差額
            r[4] = price_diff(rows, r[0], r[1], r[2], r[3])
            fix_next_diff(rows, r)
        write_rows(path, rows)
    if rest:
        write_rows(ppath, rest)
    else:
        os.remove(ppath)
    print(f"已{'捨棄' if discard else '套用'} {len(picked)} 筆：{describe(picked)}"
          + (f'；另有 {len(rest)} 筆待確認沒有列在這個 issue，保留不動' if rest else ''))


if __name__ == '__main__':
    a = sys.argv[1:]
    main(a[0], '--discard' in a, os.environ.get('ISSUE_BODY', ''), os.environ.get('EVENT') == 'issues')
