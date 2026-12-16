(() => {
  const japanese = document.documentElement.lang === "ja";
  const search = document.querySelector(".guide-search");
  const toc = document.querySelector(".toc");

  function setupContents() {
    const toggle = toc.querySelector("button");
    const list = toc.querySelector("ol");
    const mobile = matchMedia("(max-width: 850px)");
    function showList(show) {
      list.hidden = !show;
      toggle.setAttribute("aria-expanded", String(show));
      toc.scrollTop = 0;
    }
    toc.classList.add("ready");
    showList(!mobile.matches);
    mobile.addEventListener("change", () => showList(!mobile.matches));
    toggle.addEventListener("click", () => showList(list.hidden));
    toc.addEventListener("click", event => {
      if (mobile.matches && event.target.closest("a")) showList(false);
    });
    toc.addEventListener("keydown", event => {
      if (event.key === "Escape" && !list.hidden) {
        showList(false);
        toggle.focus();
      }
    });

    const entries = Array.from(list.querySelectorAll("a"), link => ({
      link,
      heading: document.getElementById(link.hash.slice(1))
    }));
    let current;
    function markChapter() {
      const edge = mobile.matches ? 105 : 60;
      const entry = entries.filter(item => item.heading.getBoundingClientRect().top <= edge).pop();
      const bottom = window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 2;
      const active = bottom ? entries.at(-1) : entry;
      if (active === current) return;
      current?.link.removeAttribute("aria-current");
      current = active;
      current?.link.setAttribute("aria-current", "location");
    }
    markChapter();
    window.addEventListener("scroll", markChapter, { passive: true });
    window.addEventListener("resize", markChapter);
    document.querySelector(".doc").addEventListener("toggle", markChapter, true);
  }

  // Index the visible guide and the contents of its disclosures, without a network request.
  function setupSearch() {
    const input = search.querySelector("input");
    const panel = search.querySelector(".results");
    const list = panel.querySelector("ul");
    const status = panel.querySelector('[role="status"]');
    const normal = text => text.normalize("NFKC").toLowerCase().replace(/[\s‐‑–—'’\-]/g, "");
    const topics = Array.from(document.querySelectorAll(".guide-section, .doc details"), section => {
      const heading = section.querySelector("h2,h3");
      const title = heading.textContent.replace(/^\d+\.\s*/, "");
      const chapter = section.parentElement.querySelector(":scope > h2")?.textContent || "";
      const body = Array.from(section.children).filter(el => el.tagName !== "DETAILS")
        .map(el => el.textContent).join(" ");
      return {
        id: section.id || heading.id, title, chapter,
        label: normal(title), keywords: normal(section.dataset.search || ""),
        text: normal(chapter + " " + body)
      };
    });
    function score(topic, words) {
      let rank = 0;
      for (const word of words) {
        if (topic.label === word) rank += 10;
        else if (topic.label.includes(word)) rank += 5;
        else if (topic.keywords.includes(word)) rank += 3;
        else if (topic.text.includes(word)) rank += 1;
        else return 0;
      }
      return rank;
    }
    function update() {
      const words = input.value.split(/\s+/).map(normal).filter(Boolean);
      list.replaceChildren();
      panel.hidden = !words.length;
      if (panel.hidden) return;
      const hits = topics.map(topic => ({ topic, rank: score(topic, words) }))
        .filter(hit => hit.rank).sort((a, b) => b.rank - a.rank);
      status.textContent = hits.length
        ? (japanese ? hits.length + "件の検索結果" : hits.length + (hits.length === 1 ? " result" : " results"))
        : (japanese ? "該当する項目がありません。別の言葉をお試しください。" : "No results. Try another keyword.");
      for (const {topic} of hits) {
        const link = document.createElement("a");
        link.href = "#" + topic.id;
        link.textContent = topic.title;
        if (topic.chapter) {
          const chapter = document.createElement("span");
          chapter.textContent = topic.chapter;
          link.append(chapter);
        }
        const li = document.createElement("li");
        li.append(link);
        list.append(li);
      }
      list.scrollTop = 0;
    }
    search.hidden = false;
    input.addEventListener("input", update);
    input.addEventListener("focus", update);
    input.addEventListener("keydown", event => {
      if (event.isComposing || panel.hidden) return;
      if (event.key === "Enter") list.querySelector("a")?.click();
      if (event.key === "ArrowDown" && list.firstChild) {
        event.preventDefault();
        list.querySelector("a").focus();
      }
    });
    search.addEventListener("keydown", event => {
      if (!event.isComposing && event.key === "Escape") {
        input.value = "";
        input.focus();
        update();
      }
    });
    search.addEventListener("click", event => {
      const link = event.target.closest("a");
      if (!link || !link.hash || event.metaKey || event.ctrlKey || event.shiftKey) return;
      panel.hidden = true;
      input.blur();
      input.value = "";
    });
    update();
  }

  function setupCopy() {
    const status = document.querySelector(".copy-status");
    let timeout;
    async function copy(target) {
      clearTimeout(timeout);
      try {
        await navigator.clipboard.writeText(target.textContent);
        status.textContent = japanese ? "コピーしました" : "Copied";
      } catch {
        // Clipboard access may be unavailable in in-app browsers.
        target.scrollIntoView({ block: "center" });
        const range = document.createRange();
        range.selectNodeContents(target);
        window.getSelection().removeAllRanges();
        window.getSelection().addRange(range);
        status.textContent = japanese ? "選択した文章をコピーしてください" : "Copy the selected text";
      }
      timeout = setTimeout(() => { status.textContent = ""; }, 2800);
    }

    for (const button of document.querySelectorAll("[data-copy]")) {
      button.addEventListener("click", () => copy(document.getElementById(button.dataset.copy)));
    }
    for (const example of document.querySelectorAll(".ask")) {
      example.addEventListener("click", () => {
        document.getElementById("question").textContent = example.textContent.trim();
        copy(document.getElementById("ask-text"));
      });
    }
  }

  if (toc) setupContents();
  if (search) setupSearch();
  if (document.querySelector(".copy-status")) setupCopy();
})();
