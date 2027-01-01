// サイドバーの行に出す、TODDのタスクを開くマーク。

import { h_flex } from "gpui-base";
import { svg } from "gpui-kit";
import { panes, spaces } from "herdr";
import { Source, act, folderOf, todd } from "./todd.js";

export class Marks {
  constructor(cx) {
    this.hovered = null;
    // フォルダ -> その作業場のタスク
    this.tasks = new Source(cx, {
      key: () => JSON.stringify(this.folders()),
      load: async () => {
        const folders = this.folders();
        if (!folders.length) return {};
        const found = await todd("workspace", "locate", "--json", "--", ...folders);
        return Object.fromEntries(found.map((item) => [item.folder, item]));
      },
      interval: 60000,
    });
  }

  folders() {
    const all = panes();
    return [...new Set(spaces().map((space) => folderOf(space, all)).filter(Boolean))].sort();
  }

  hover(space, isOver, cx) {
    if (isOver ? this.hovered === space.id : this.hovered !== space.id) return;
    this.hovered = isOver ? space.id : null;
    cx.notify();
  }

  /** マウスを載せている行のタスク。なければ `null` */
  taskOf(space) {
    if (this.hovered !== space.id) return null;
    return this.tasks.value?.[folderOf(space, panes())] ?? null;
  }

  /** 行の右端に重ねる。行の選択や並べ替えが始まらないように、押したことを行に伝えない。 */
  mark(space, task, t) {
    return h_flex().id(`todd-${space.id}`).absolute().right(4).top(0).bottom(0).items_center()
      .child(h_flex().id(`todd-open-${space.id}`).size(22).items_center().justify_center().rounded(6).cursor_pointer()
        .bg(t.raised).text_color(t.muted).hover((s) => s.bg(t.selected).text_color(t.foreground))
        .tooltip(`TODDで開く: ${task.title}`)
        .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
        .on_mouse_up("left", (_e, cx) => cx.stop_propagation())
        .on_click((_e, cx) => {
          cx.stop_propagation();
          act(cx, ["select", task.task, "--open"]);
        })
        .child(svg("mods/todd-side/todd.svg").size(14)));
  }
}
