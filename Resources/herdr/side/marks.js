// サイドバーの行に出す、TODDのタスクを開くマークと、完了の画面を開く枠。

import { Popup, h_flex, v_flex } from "gpui-base";
import { div, svg } from "gpui-kit";
import { panes, spaces } from "herdr";
import { Source, act, folderOf, todd } from "./todd.js";

/** マークと枠からマウスが外れて、枠を閉じるまでの時間 */
const CLOSE_DELAY = 200;

export class Marks {
  constructor(cx) {
    this.hovered = null;
    // 枠を出している行のIDと、マウスが載っている部分
    this.card = null;
    this.over = new Set();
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

  /** 行の作業場のタスク。なければ `null` */
  find(space) {
    return this.tasks.value?.[folderOf(space, panes())] ?? null;
  }

  /** 枠を出している行のID。その行やタスクがなくなっていれば `null` */
  opened() {
    const space = this.card && spaces().find((space) => space.id === this.card);
    const task = space && this.find(space);
    return task && !task.done ? space.id : null;
  }

  /** マークを出す行のタスク。なければ `null`。枠は次の行に重なるので、出している間は、その行のマークを残す。 */
  taskOf(space) {
    return (this.opened() ?? this.hovered) === space.id ? this.find(space) : null;
  }

  /** マークか枠(`part`)にマウスが載ったか、外れた。マークから枠へ移れるように、少し待ってから閉じる。 */
  point(space, part, isOver, cx) {
    if (isOver) {
      if (this.opened() !== space.id) {
        // 枠を閉じる前に、別の行のマークに載ることはない。
        this.card = space.id;
        this.over.clear();
        cx.notify();
      }
      this.over.add(part);
      return;
    }
    if (this.card !== space.id) return;
    this.over.delete(part);
    cx.timer.after(CLOSE_DELAY, (cx) => {
      if (this.card === space.id && !this.over.size) this.close(cx);
    });
  }

  close(cx) {
    this.card = null;
    this.over.clear();
    cx.notify();
  }

  /** 行の右端に重ねる。行の選択や並べ替えが始まらないように、押したことを行に伝えない。 */
  mark(space, task, t) {
    const button = h_flex().id(`todd-open-${space.id}`).size(22).items_center().justify_center().rounded(6).cursor_pointer()
      .bg(t.raised).text_color(t.muted).hover((s) => s.bg(t.selected).text_color(t.foreground))
      .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
      .on_mouse_up("left", (_e, cx) => cx.stop_propagation())
      .on_click((_e, cx) => {
        cx.stop_propagation();
        act(cx, ["select", task.task, "--open"]);
      })
      .child(svg("mods/todd-side/todd.svg").size(14));
    return h_flex().id(`todd-${space.id}`).absolute().right(4).top(0).bottom(0).items_center()
      .child(task.done ? button.tooltip(`TODDで開く: ${task.title}`)
        : Popup.new(`todd-popup-${space.id}`, button.on_hover((isOver, cx) => this.point(space, "mark", isOver, cx)))
          .anchor("top_right")
          .when(this.opened() === space.id, (el) => el.content(this.done(space, task, t))));
  }

  /** マークの下に出す、完了の画面を開く枠。下に重なった行に、押したことを伝えない。 */
  done(space, task, t) {
    return v_flex().id(`todd-card-${space.id}`).w(220).mt(4).p(8).gap(8).rounded(8).border_1().border_color(t.border).bg(t.popover).shadow_lg()
      .on_hover((isOver, cx) => this.point(space, "card", isOver, cx))
      .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
      .on_mouse_up("left", (_e, cx) => cx.stop_propagation())
      .on_mouse_down("right", (_e, cx) => cx.stop_propagation())
      .child(div().w_full().truncate().text_size(12).text_color(t.muted).child(task.title))
      .child(h_flex().justify_end()
        .child(h_flex().id(`todd-done-${space.id}`).flex_none().h(24).px(10).gap(5).items_center().rounded(6).cursor_pointer().text_size(12)
          .bg(t.solid).text_color(t.solid_foreground).hover((s) => s.opacity(0.85))
          .on_click((_e, cx) => {
            cx.stop_propagation();
            this.close(cx);
            act(cx, ["completion", "open", task.task]);
          })
          .child(svg("mods/todd-side/check.svg").size(12).flex_none().text_color(t.solid_foreground))
          .child("Done")));
  }
}
