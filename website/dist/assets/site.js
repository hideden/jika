// Both languages use the same ids, so the language links keep the reader's place on the page.
const languageLinks = document.querySelectorAll(".language-link");

function followHash() {
  languageLinks.forEach(link => { link.hash = location.hash; });
  // A link to a question in the connection section opens its answer.
  const target = location.hash && document.getElementById(decodeURIComponent(location.hash.slice(1)));
  const question = target && target.closest("details");
  if (question) question.open = true;
}
followHash();
window.addEventListener("hashchange", followHash);

// A copy button copies the element named by data-copy. Where the browser refuses, the text is selected for ⌘C.
document.querySelectorAll("[data-copy]").forEach(button => {
  const label = button.textContent;
  button.addEventListener("click", async () => {
    const target = document.getElementById(button.dataset.copy);
    try {
      await navigator.clipboard.writeText(target.textContent);
      button.textContent = button.dataset.copied;
    } catch {
      const range = document.createRange();
      range.selectNodeContents(target);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      button.textContent = button.dataset.select;
    }
    setTimeout(() => { button.textContent = label; }, 2000);
  });
});

// A question chip puts its question into the request it belongs to.
document.querySelectorAll("[data-question]").forEach(chip => {
  chip.addEventListener("click", () => {
    document.getElementById(chip.dataset.question).textContent = chip.dataset.text;
    chip.parentElement.querySelectorAll("[data-question]").forEach(other => {
      other.setAttribute("aria-pressed", String(other === chip));
    });
  });
});
