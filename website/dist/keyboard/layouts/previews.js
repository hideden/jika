(() => {
  const select = document.getElementById("preview-device");
  const pagePicker = document.querySelector("[data-page-picker]");
  const translation = document.querySelector(".language-link");
  const panels = document.querySelectorAll("[data-keyboard-preview]");
  const japanese = document.documentElement.lang === "ja";
  const validDevices = ["iphone", "ipad", "duo-outer", "duo-inner"];
  const base = "/keyboard/layouts/previews/";
  const hint = new URL(location.href).searchParams.get("device");
  select.value = validDevices.includes(hint) ? hint : "auto";

  function detectedDevice() {
    const ua = navigator.userAgent;
    const short = Math.min(screen.width, screen.height);
    const long = Math.max(screen.width, screen.height);
    const phone = /iPhone|iPod/i.test(ua);
    // Safari on iPad can send a desktop user agent. Desktop visitors preview iPhone initially.
    const touchMac = /Mac/i.test(navigator.platform) && navigator.maxTouchPoints > 1;
    if (/iPad/i.test(ua)) return "ipad";
    if (!phone && !touchMac) return "iphone";
    // A desktop-mode Duo has the same screen dimensions in either orientation.
    if (!phone) {
      if (short === 466 && long === 678) return "duo-outer";
      if (short === 669 && long === 951) return "duo-inner";
      return "ipad";
    }
    // Mirrors TerminalKeyboardLayout.geometry; screen dimensions survive split views and browser chrome.
    if (!short || long / short >= 1.6) return "iphone";
    return Math.abs(short - 466) <= Math.abs(short - 669) ? "duo-outer" : "duo-inner";
  }

  let boards;
  let shown;
  const autoOption = select.querySelector('option[value="auto"]');
  const autoLabel = autoOption.textContent;
  function update() {
    const auto = detectedDevice();
    const current = select.value === "auto" ? auto : select.value;
    const deviceName = select.querySelector('option[value="' + current + '"]').textContent;
    const autoName = select.querySelector('option[value="' + auto + '"]').textContent;
    autoOption.textContent = japanese ? autoLabel + "（" + autoName + "）" : autoLabel + " (" + autoName + ")";
    const otherLanguage = new URL(translation.href);
    if (select.value === "auto") otherLanguage.searchParams.delete("device");
    else otherLanguage.searchParams.set("device", current);
    translation.href = otherLanguage.href;
    const selection = current + "/" + pagePicker.value;
    if (!boards || shown === selection) return;
    for (const panel of panels) {
      const id = panel.dataset.keyboardPreview;
      const sample = id === "jika-toolbox" || id === "jika-toolbox-en";
      const subpage = sample && pagePicker.value !== "menu" ? pagePicker.value : "";
      const pageName = sample ? [pagePicker.selectedOptions[0].textContent] : [];
      for (const img of panel.querySelectorAll("img[data-orientation]")) {
        const orientation = img.dataset.orientation;
        const info = boards[id][current][orientation];
        const size = subpage ? info.pages[subpage] : info;
        const folder = subpage ? id + "/" + subpage : id;
        const source = base + folder + "/" + current + "-" + orientation + ".webp";
        const direction = orientation === "portrait" ? (japanese ? "縦向き" : "Portrait") : (japanese ? "横向き" : "Landscape");
        const notes = [];
        if (info.fallback) notes.push(japanese ? "標準配列" : "Standard layout");
        if (info.mode === "compact") notes.push(japanese ? "コンパクト" : "Compact");
        img.width = size.width;
        img.height = size.height;
        img.alt = [panel.dataset.previewName, ...pageName, deviceName, direction, ...notes].join(" · ");
        img.closest(".preview-image").href = source;
        if (img.getAttribute("src") !== source) img.src = source;
        panel.querySelector('[data-preview-note="' + orientation + '"]').textContent = notes.join(" · ");
      }
    }
    shown = selection;
  }

  select.addEventListener("change", () => {
    const url = new URL(location.href);
    if (select.value === "auto") url.searchParams.delete("device");
    else url.searchParams.set("device", select.value);
    history.replaceState(null, "", url);
    update();
  });
  pagePicker.addEventListener("change", update);
  window.addEventListener("resize", update);
  window.addEventListener("pageshow", update);
  screen.orientation?.addEventListener("change", update);
  update();
  fetch(base + "manifest.json").then(response => {
    if (!response.ok) throw new Error("Cannot load keyboard previews");
    return response.json();
  }).then(manifest => {
    boards = manifest;
    update();
    pagePicker.disabled = false;
  }).catch(() => {
    // The generated HTML already contains the iPhone previews and working downloads.
    select.value = "iphone";
    select.disabled = true;
  });
})();
