const platform = navigator.userAgentData?.platform || navigator.platform;
const downloads = document.querySelector(".download-platforms");
const current = [...downloads.children].find(group => platform.toLowerCase().startsWith(group.dataset.platform.replace("macos", "mac").replace("windows", "win")));
if (current) {
  current.classList.add("preferred");
  downloads.prepend(current);
}
