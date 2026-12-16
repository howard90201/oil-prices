#!/usr/bin/env python3
"""處理待確認的油價（oil_prices_pending.csv）。

用法：
  python3 apply_oil_pending.py data/oil_prices.csv           確認無誤：全部搬進正式資料，狀態改「已確認」
  python3 apply_oil_pending.py data/oil_prices.csv --discard 價格抓錯：全部丟掉

處理完刪除待確認檔，印出一行結果。
"""
import os, sys
from update_oil_prices import pending_path, read_rows, write_rows


def main(path, discard=False):
    ppath = pending_path(path)
    pend = read_rows(ppath)
    if not pend:
        print('沒有待確認的油價')
        return
    if discard:
        os.remove(ppath)
        print(f'已捨棄 {len(pend)} 筆待確認油價')
        return
    rows = read_rows(path)
    for r in sorted(pend, key=lambda r: r[3]):
        if any(x[0] == r[0] and x[1] == r[1] and x[3] == r[3] for x in rows):
            continue
        prev = [x for x in rows if x[0] == r[0] and x[1] == r[1] and x[3] < r[3]]
        p = max(prev, key=lambda x: x[3]) if prev else None
        r[4] = round(r[2] - float(p[2]), 1) if p else ''
        r[6] = '已確認'
        rows.append(r)
    write_rows(path, rows)
    os.remove(ppath)
    print(f'已套用 {len(pend)} 筆：' + '、'.join(f'{r[0]}{r[1]} {r[3][:10]} {r[2]}' for r in pend))


if __name__ == '__main__':
    a = sys.argv[1:]
    main(a[0], '--discard' in a)
