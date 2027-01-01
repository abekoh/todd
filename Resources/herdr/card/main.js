// 表示中のスペースのタスクについて、完了にできることか、PRと成果物の状態を、右下に出す。

import { View, div, svg } from "gpui-kit";
import { h_flex, v_flex } from "gpui-base";
import { agents, panes, spaces, theme } from "herdr";
import { Source, act, folderOf, todd } from "./todd.js";

const PULL = {
  open: ["Open", "done"], draft: ["Draft", "dim"], merged: ["Merged", "ansi5"], closed: ["Closed", "blocked"], unknown: ["未取得", "dim"],
};

/** `https://github.com/example/app/pull/1` -> `example/app#1` */
const shortPull = (url) => url.replace(/^https:\/\/[^/]+\//, "").replace("/pull/", "#");

export default class Card extends View {
  init(_props, cx) {
    this.confirming = new Set();
    this.source = new Source(cx, {
      key: () => {
        const space = this.space();
        const states = agents().filter((agent) => agent.space === space?.id).map((agent) => [agent.address, agent.status]);
        return JSON.stringify([space?.id, folderOf(space, panes()), states]);
      },
      load: async () => {
        const folder = folderOf(this.space(), panes());
        if (!folder) return null;
        const [found] = await todd("workspace", "locate", "--json", "--", folder);
        return found ? { folder, ...await todd("completion", "show", found.task, "--json") } : null;
      },
      interval: 30000,
    });
  }

  space() {
    return spaces().find((space) => space.active);
  }

  /** いま出す内容。なければ `null` */
  content() {
    const value = this.source.value;
    // スペースを切り替えた直後は、前のスペースのタスクが残っている。
    if (!value || value.done || value.folder !== folderOf(this.space(), panes())) return null;
    const pulls = value.pullRequests.map((pull) => ({ url: pull.url, state: pull.state === "open" && pull.isDraft ? "draft" : pull.state }));
    const outputs = value.outputs.map(({ url, title, confirmed }) => ({ url, title, confirmed }));
    if (!value.isCandidate && !pulls.length && !outputs.length) return null;
    const seen = JSON.stringify(value.isCandidate ? ["candidate"] : [pulls, outputs]);
    if (localStorage.getItem(`closed.${value.id}`) === seen) return null;
    return { id: value.id, title: value.title, isCandidate: value.isCandidate, pulls, outputs, seen };
  }

  /** ドラッグでカードが動き出さないように、押したことをカードに伝えない。 */
  button(id, t, label, action) {
    return h_flex().id(id).flex_none().h(24).px(10).items_center().rounded(6).cursor_pointer().text_size(12)
      .bg(t.raised).text_color(t.foreground).hover((s) => s.bg(t.hover))
      .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
      .on_click((_e, cx) => action(cx)).child(label);
  }

  link(id, t, label, url) {
    return div().id(id).flex_1().min_w(0).truncate().cursor_pointer().text_color(t.foreground).hover((s) => s.text_color(t.accent))
      .tooltip(url)
      .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
      .on_click((_e, cx) => cx.open_url(url)).child(label);
  }

  row() {
    return h_flex().min_h(24).gap(10).items_center().text_size(12.5);
  }

  confirm(task, url, cx) {
    if (this.confirming.has(url)) return;
    this.confirming.add(url);
    cx.notify();
    act(cx, ["task", "output", "confirm", task, "--url", url], (cx) => {
      this.confirming.delete(url);
      this.source.refresh(cx);
      cx.notify();
    });
  }

  render() {
    const t = theme(), shown = this.content();
    if (!shown) return div();
    return v_flex().id("todd-card").w(320).px(14).py(8).gap(6)
      .child(h_flex().gap(8).items_center()
        .child(svg("mods/todd-card/todd.svg").size(14).flex_none().text_color(t.muted))
        .child(div().flex_1().min_w(0).truncate().text_size(12).text_color(t.muted).tooltip(shown.title).child(shown.title))
        .child(h_flex().id("todd-close").flex_none().size(20).items_center().justify_center().rounded(5).cursor_pointer()
          .text_color(t.dim).hover((s) => s.bg(t.hover).text_color(t.foreground)).tooltip("内容が変わるまで隠す")
          .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
          .on_click((_e, cx) => {
            localStorage.setItem(`closed.${shown.id}`, shown.seen);
            cx.notify();
          }).child("×")))
      .when(shown.isCandidate, (el) => el.child(this.row()
        .child(div().flex_1().min_w(0).text_color(t.foreground).child("TODDタスクを完了にしますか？"))
        .child(this.button("todd-done", t, "Done", (cx) => act(cx, ["completion", "open", shown.id]))
          .bg(t.solid).text_color(t.solid_foreground).hover((s) => s.opacity(0.85)))))
      .when(!shown.isCandidate, (el) => el
        .children(shown.pulls.map((pull, index) => {
          const [label, color] = PULL[pull.state] ?? PULL.unknown;
          return this.row().child(this.link(`todd-pull-${index}`, t, shortPull(pull.url), pull.url))
            .child(div().flex_none().text_size(12).text_color(t[color]).child(label));
        }))
        .children(shown.outputs.map((output, index) => this.row()
          .child(this.link(`todd-output-${index}`, t, output.title, output.url))
          .child(output.confirmed ? div().flex_none().text_size(12).text_color(t.dim).child("確認済み")
            : this.button(`todd-confirm-${index}`, t, this.confirming.has(output.url) ? "記録中…" : "確認した", (cx) => this.confirm(shown.id, output.url, cx))))));
  }
}
