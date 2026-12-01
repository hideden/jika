const showcase = document.querySelector("[data-showcase]");
const choices = showcase.querySelector(".feature-choices");
const tabs = Array.from(choices.querySelectorAll(".feature-choice"));
const panels = tabs.map(tab => document.getElementById(tab.hash.slice(1)));
const narrowLayout = window.matchMedia("(max-width: 760px)");
const languageLinks = document.querySelectorAll(".language-link");

function linkToTranslation(hash) {
  languageLinks.forEach(link => { link.hash = hash; });
}

function selectFeature(index) {
  tabs.forEach((tab, position) => {
    const selected = position === index;
    tab.setAttribute("aria-selected", String(selected));
    tab.tabIndex = selected ? 0 : -1;
    panels[position].hidden = !selected;
  });
  linkToTranslation(tabs[index].hash);
}

choices.setAttribute("role", "tablist");
showcase.classList.add("enhanced");
function updateOrientation() {
  choices.setAttribute("aria-orientation", narrowLayout.matches ? "horizontal" : "vertical");
}
updateOrientation();
narrowLayout.addEventListener("change", updateOrientation);
tabs.forEach((tab, index) => {
  const panel = panels[index];
  const description = document.createElement("p");
  description.className = "panel-description";
  description.textContent = tab.querySelector("small").textContent;
  panel.append(description);
  tab.setAttribute("role", "tab");
  tab.setAttribute("aria-controls", panel.id);
  panel.setAttribute("role", "tabpanel");
  panel.setAttribute("aria-labelledby", tab.id);
  panel.tabIndex = 0;
  tab.addEventListener("click", event => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    selectFeature(index);
  });
  tab.addEventListener("keydown", event => {
    const target = {
      [narrowLayout.matches ? "ArrowRight" : "ArrowDown"]: (index + 1) % tabs.length,
      [narrowLayout.matches ? "ArrowLeft" : "ArrowUp"]: (index - 1 + tabs.length) % tabs.length,
      Home: 0,
      End: tabs.length - 1
    }[event.key];
    if (target !== undefined) {
      event.preventDefault();
      selectFeature(target);
      tabs[target].focus();
    } else if (event.key === " ") {
      event.preventDefault();
      selectFeature(index);
    }
  });
});

function selectLinkedFeature() {
  const index = tabs.findIndex(tab => tab.hash === location.hash);
  if (index >= 0) selectFeature(index);
  linkToTranslation(location.hash);
}
selectFeature(0);
selectLinkedFeature();
window.addEventListener("hashchange", selectLinkedFeature);
