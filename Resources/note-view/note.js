// NoteのMarkdownを表示する。アプリが showNote を呼び、内容と配色を渡す。
"use strict";
(() => {
  const attachmentPrefix = "../attachments/";
  const imageName = /\.(png|jpe?g|gif|webp|heic|heif|avif|tiff?|bmp|svg)$/i;

  const markdown = markdownit({ html: false, breaks: true, linkify: false });
  const escape = markdown.utils.escapeHtml;

  // MARK: リンクと画像

  /** リンク先。編集欄と同じく、添付のほかの相対パスは開けないので、リンクにしない。 */
  function destination(href) {
    // そのまま付けると、WebKitが `..` を取り除いてしまう。
    if (href.startsWith(attachmentPrefix)) return "todd-attachment:" + encodeURIComponent(href);
    return /^[a-z][a-z0-9+.-]*:/i.test(href) ? href : null;
  }

  const isAttachedImage = (href) => href.startsWith(attachmentPrefix) && imageName.test(href);

  /** `[[ID|題名]]` の形の、タスクへのリンク */
  markdown.inline.ruler.before("link", "task_link", (state, silent) => {
    const match = /^\[\[([0-9a-f-]{36})(?:\|([^\]\n]*))?\]\]/.exec(state.src.slice(state.pos, state.posMax));
    if (!match) return false;
    if (!silent) {
      state.push("link_open", "a", 1).attrs = [["href", "todd-task:" + match[1]]];
      state.push("text", "", 0).content = match[2] || match[1];
      state.push("link_close", "a", -1);
    }
    state.pos += match[0].length;
    return true;
  });

  /** 添付の画像は本文の中に出し、外部の画像はリンクで示す。文字だけのURLもリンクにする。 */
  markdown.core.ruler.push("note_links", (state) => {
    const make = (type, tag, nesting, values) => Object.assign(new state.Token(type, tag, nesting), values);
    const link = (href, content) => [
      make("link_open", "a", 1, { attrs: [["href", href]] }), ...content, make("link_close", "a", -1),
    ];
    const text = (content) => make("text", "", 0, { content });
    const picture = (href, alt) => make("note_image", "img", 0, { content: alt, meta: href });

    function linkURLs(token) {
      const result = [];
      let end = 0;
      for (const match of token.content.matchAll(/(?<![(\w])https?:\/\/[^\s<>()「」、。]+/g)) {
        result.push(text(token.content.slice(end, match.index)), ...link(match[0], [text(match[0])]));
        end = match.index + match[0].length;
      }
      return end === 0 ? [token] : [...result, text(token.content.slice(end))];
    }

    for (const block of state.tokens) {
      if (block.type !== "inline") continue;
      const result = [];
      let isInLink = false;
      for (let index = 0; index < block.children.length; index++) {
        const token = block.children[index];
        if (token.type === "link_open") {
          const href = token.attrGet("href"), target = destination(href);
          if (isAttachedImage(href)) {
            const end = block.children.findIndex((other, position) => position > index && other.type === "link_close");
            const alt = block.children.slice(index + 1, end).map((other) => other.content).join("");
            result.push(...link(target, [picture(href, alt)]));
            index = end;
            continue;
          }
          isInLink = true;
          if (target) token.attrSet("href", target); else token.attrs = [];
          result.push(token);
        } else if (token.type === "link_close") {
          isInLink = false;
          result.push(token);
        } else if (token.type === "image") {
          const href = token.attrGet("src"), target = destination(href);
          const content = isAttachedImage(href) || href.startsWith("data:image/")
            ? picture(href, token.content) : text(token.content || href);
          result.push(...(isInLink || !target || href.startsWith("data:") ? [content] : link(target, [content])));
        } else if (token.type === "text" && !isInLink) {
          result.push(...linkURLs(token));
        } else {
          result.push(token);
        }
      }
      block.children = result;
    }
  });

  markdown.renderer.rules.note_image = (tokens, index) => {
    const { content, meta } = tokens[index];
    const source = meta.startsWith("data:") ? meta : "/attachment?" + encodeURIComponent(meta);
    return `<img src="${escape(source)}" alt="${escape(content)}">`;
  };

  // 読み込めない画像は、名前で示す。リンクは残るので、開こうとすれば理由が分かる。
  document.addEventListener("error", (event) => {
    if (!(event.target instanceof HTMLImageElement)) return;
    const label = document.createElement("span");
    label.className = "missing";
    label.textContent = `${event.target.alt || "画像"}(表示できません)`;
    event.target.replaceWith(label);
  }, true);

  // MARK: チェックボックスと表

  markdown.core.ruler.push("task_list", (state) => {
    state.tokens.forEach((token, index) => {
      const item = state.tokens[index - 2], first = token.children?.[0];
      if (token.type !== "inline" || item?.type !== "list_item_open" || first?.type !== "text") return;
      const match = /^\[([ xX])\]\s+/.exec(first.content);
      if (!match) return;
      first.content = first.content.slice(match[0].length);
      const box = new state.Token("checkbox", "input", 0);
      box.meta = match[1] !== " ";
      token.children.unshift(box);
      item.attrJoin("class", "task");
    });
  });
  markdown.renderer.rules.checkbox = (tokens, index) => `<input type="checkbox" disabled${tokens[index].meta ? " checked" : ""}>`;

  markdown.renderer.rules.table_open = () => '<div class="table"><table>\n';
  markdown.renderer.rules.table_close = () => "</table></div>\n";

  // MARK: コードブロック

  const language = (token) => token.info.trim().split(/\s+/)[0].toLowerCase();

  markdown.renderer.rules.fence = (tokens, index) => {
    const token = tokens[index], name = language(token);
    if (name === "mermaid") return `<div class="mermaid-source">${escape(token.content)}</div>`;
    const code = hljs.getLanguage(name) ? hljs.highlight(token.content, { language: name, ignoreIllegals: true }).value : escape(token.content);
    return `<pre><code>${code}</code></pre>\n`;
  };

  let loadingMermaid;
  /** 大きいので、図のあるNoteを開いたときに初めて読み込む。 */
  function loadMermaid() {
    return loadingMermaid ??= new Promise((resolve, reject) => {
      const script = document.createElement("script");
      script.src = "vendor/mermaid.min.js";
      script.onload = () => {
        mermaid.initialize({ startOnLoad: false, securityLevel: "strict" });
        resolve(mermaid);
      };
      script.onerror = () => reject(new Error("Mermaidを読み込めません"));
      document.head.append(script);
    });
  }

  let diagrams = 0;
  async function draw(element, isDark) {
    const source = element.textContent;
    const result = document.createElement("div");
    try {
      const mermaid = await loadMermaid();
      const { svg } = await mermaid.render(`diagram-${diagrams++}`, source, {
        config: { theme: isDark ? "dark" : "default", fontFamily: "-apple-system, sans-serif" },
      });
      result.className = "diagram";
      result.innerHTML = svg;
    } catch (error) {
      result.className = "diagram-error";
      const message = document.createElement("p"), code = document.createElement("pre");
      message.textContent = "図を表示できません: " + (error.shortMessage || error.message || error);
      code.append(Object.assign(document.createElement("code"), { textContent: source }));
      result.append(message, code);
    }
    element.replaceWith(result);
  }

  // MARK: 表示

  /** 段落や表などの、いちばん外側のまとまりごとのHTML */
  function blocks(text) {
    const environment = {}, tokens = markdown.parse(text, environment), result = [];
    let start = 0, depth = 0;
    tokens.forEach((token, index) => {
      depth += token.nesting;
      if (depth > 0) return;
      result.push(markdown.renderer.render(tokens.slice(start, index + 1), markdown.options, environment));
      start = index + 1;
    });
    return result;
  }

  const sources = new WeakMap();
  let latest = 0, shown;

  /** 変わらなかったまとまりは、要素ごと使い回す。図や画像を作り直さず、読んでいた位置も保てる。 */
  window.showNote = async ({ id, text, colors, isDark }) => {
    const turn = ++latest;
    for (const [name, value] of Object.entries(colors)) document.documentElement.style.setProperty("--" + name, value);
    document.documentElement.toggleAttribute("data-dark", isDark);

    const root = document.getElementById("note"), old = [...root.children], reusable = new Map();
    for (const element of old) {
      const source = sources.get(element);
      reusable.set(source, [...(reusable.get(source) ?? []), element]);
    }
    const added = [];
    const elements = blocks(text).map((html) => {
      // 図の色は描くときに決まるので、明暗が変わったら描き直す。
      const source = html.includes("mermaid-source") ? `${isDark}:${html}` : html;
      const existing = reusable.get(source)?.shift();
      if (existing) return existing;
      const element = document.createElement("div");
      element.innerHTML = html;
      sources.set(element, source);
      added.push(element);
      return element;
    });
    for (const element of added) {
      for (const diagram of element.querySelectorAll(".mermaid-source")) await draw(diagram, isDark);
    }
    // 図を描いている間に、次の内容を渡されていたら任せる。
    if (turn !== latest) return;

    const isSame = id === shown, top = scrollY;
    shown = id;
    // 画面の上端に近い、残る要素を目印にする。
    const first = Math.max(0, old.findIndex((element) => element.getBoundingClientRect().bottom > 0));
    const kept = new Set(elements);
    const anchor = [...old.slice(first), ...old.slice(0, first).reverse()].find((element) => kept.has(element));
    const position = anchor?.getBoundingClientRect().top;
    root.replaceChildren(...elements);
    if (!isSame) scrollTo(0, 0);
    else scrollTo(0, anchor ? scrollY + anchor.getBoundingClientRect().top - position : top);
  };
})();
