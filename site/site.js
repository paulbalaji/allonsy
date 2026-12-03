const copyStatus = document.querySelector("#copy-status");

if (navigator.clipboard) {
  for (const button of document.querySelectorAll("[data-copy]")) {
    const target = document.getElementById(button.dataset.copy);
    const label = button.textContent;
    let resetLabel;
    button.hidden = false;
    button.addEventListener("click", async () => {
      let message;
      try {
        await navigator.clipboard.writeText(target.textContent);
        button.textContent = "Copied";
        message = "Commands copied to the clipboard.";
      } catch {
        button.textContent = "Copy failed";
        message = "Could not copy. Select and copy the commands directly.";
      }
      copyStatus.textContent = message;
      window.clearTimeout(resetLabel);
      resetLabel = window.setTimeout(() => {
        button.textContent = label;
        if (copyStatus.textContent === message) copyStatus.textContent = "";
      }, 2500);
    });
  }
}
