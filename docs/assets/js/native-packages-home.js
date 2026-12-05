// Copy buttons for the install boxes, and the film plays by itself
// unless the reader asked for less motion.
(function () {
  document.querySelectorAll(".np-copy").forEach(function (button) {
    button.addEventListener("click", function () {
      var text = button.getAttribute("data-copy");
      var done = function (label) {
        button.textContent = label;
        setTimeout(function () { button.textContent = "Copy"; }, 1600);
      };
      if (!navigator.clipboard) return done("Select it");
      navigator.clipboard.writeText(text).then(function () { done("Copied"); }, function () { done("Select it"); });
    });
  });
  var film = document.querySelector(".np-film video");
  if (film && !window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
    film.play().catch(function () {});
  }
})();
