// TODDのmodに共通の処理。TODDが、サイドバーとカードの両方のフォルダに写す。

import { checking, exec, home, notify, window } from "herdr";

/** 設定画面の「連携」で登録した `todd` を実行し、JSONの出力を返す。 */
export async function todd(...args) {
  const result = await exec(`${home()}/.local/bin/todd`, args, { timeout: 15000 });
  if (result.code !== 0) throw new Error((result.stderr || result.stdout).trim());
  return args.includes("--json") ? JSON.parse(result.stdout) : null;
}

/** オーナーの操作から実行する。失敗したら知らせる。 */
export function act(cx, args, done) {
  cx.spawn(async (cx) => {
    try {
      await todd(...args);
    } catch (error) {
      notify({ title: "TODD", body: String(error.message ?? error), level: "error" });
    }
    done?.(cx);
  });
}

/** スペースの最初の端末がいるフォルダ。別のマシンのスペースは扱わない。 */
export function folderOf(space, panes) {
  if (!space || space.machine) return null;
  const tabs = new Set(space.tabs.map((tab) => tab.id));
  return panes.find((pane) => tabs.has(pane.tab) && pane.cwd)?.cwd || space.folder || null;
}

/** 変わったかを見る間隔。Herdrが持っている値を比べるだけで、`todd` は呼ばない。 */
const TICK = 1000;
/** AIが止まったことは、TODDに少し遅れて伝わるので、もう一度読む。 */
const SETTLE = 4000;

/**
 * `todd` から読んだ値。`key()` が変わったとき、窓に戻ってきたとき、`interval` が過ぎたときに読み直す。
 * 窓が見えていなければ止める。
 */
export class Source {
  constructor(cx, { key, load, interval }) {
    Object.assign(this, { key, load, interval });
    this.value = null;
    this.at = 0;
    if (checking()) return;
    cx.timer.every(TICK, (cx) => this.tick(cx));
    this.tick(cx);
  }

  tick(cx) {
    const shown = window();
    if (!shown?.visible) return;
    const key = this.key(), now = Date.now();
    const returned = shown.active && !this.active;
    this.active = shown.active;
    if (key !== this.last) this.again = now + SETTLE;
    const settled = this.again && now >= this.again;
    if (settled) this.again = null;
    if (key !== this.last || returned || settled || now - this.at >= this.interval) this.refresh(cx);
  }

  refresh(cx) {
    this.last = this.key();
    this.at = Date.now();
    if (this.busy) {
      this.stale = true;
      return;
    }
    this.busy = true;
    cx.spawn(async (cx) => {
      let value = this.value;
      do {
        this.stale = false;
        try {
          value = await this.load();
        } catch {
          // `todd` がないか、読めない。古い内容で押せるボタンを残さない。
          value = null;
        }
      } while (this.stale);
      this.busy = false;
      if (JSON.stringify(value) === JSON.stringify(this.value)) return;
      this.value = value;
      cx.notify();
    });
  }
}
