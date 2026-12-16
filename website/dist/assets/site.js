// Both languages use the same fragment IDs. Preserve links from the apps and older guides.
function revealTopic() {
  // The browser may not have resolved :target yet on an initial page load.
  let target;
  try {
    target = document.getElementById(decodeURIComponent(location.hash.slice(1)));
  } catch {
    return;
  }
  const topic = target?.closest("details");
  if (!topic) return;
  topic.open = true;
  if (topic.matches(".tool-list details") && matchMedia("(min-width: 761px)").matches) {
    topic.closest(".showcase").scrollIntoView({ block: "start" });
  } else {
    target.scrollIntoView({ block: "start" });
  }
}

function followHash() {
  document.querySelectorAll(".language-link").forEach(link => { link.hash = location.hash; });
  if (location.hash) revealTopic();
}

window.addEventListener("hashchange", followHash);
window.addEventListener("DOMContentLoaded", followHash);

// A second visit to the same fragment doesn't fire hashchange.
document.addEventListener("click", event => {
  const link = event.target.closest('a[href^="#"]');
  if (link && link.hash && link.hash === location.hash) {
    revealTopic();
  }
});

// Keep the activated summary visible when the previous screenshot collapses above it.
for (const tool of document.querySelectorAll(".tool-list details")) {
  tool.addEventListener("toggle", () => {
    if (!tool.open) return;
    for (const other of document.querySelectorAll(".tool-list details[open]")) {
      if (other !== tool) other.open = false;
    }
    if (tool.matches(":focus-within") && tool.getBoundingClientRect().top < 0) {
      tool.scrollIntoView({ block: "start" });
    }
  });
}
