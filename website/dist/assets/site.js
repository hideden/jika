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
