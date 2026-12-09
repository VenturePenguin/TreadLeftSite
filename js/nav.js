/* Shared site navigation behavior — used by every page via the unified nav partial. */
(function () {
  // Sticky nav shadow/border once scrolled
  var mainNav = document.getElementById('main-nav');
  if (mainNav) {
    window.addEventListener('scroll', function () {
      if (window.scrollY > 10) {
        mainNav.style.borderBottomColor = 'rgba(226, 232, 240, 1)';
        mainNav.style.boxShadow = '0 1px 2px 0 rgba(0, 0, 0, 0.05)';
      } else {
        mainNav.style.borderBottomColor = 'transparent';
        mainNav.style.boxShadow = 'none';
      }
    }, { passive: true });
  }

  // Close the mobile menu if the viewport grows past the mobile breakpoint
  window.addEventListener('resize', function () {
    if (window.innerWidth >= 768) {
      var menu = document.getElementById('mobile-menu');
      if (menu && !menu.classList.contains('hidden')) toggleMobileMenu();
    }
  });
})();

// Mobile menu toggle (global — invoked from inline onclick handlers)
function toggleMobileMenu() {
  var menu = document.getElementById('mobile-menu');
  var hamburger = document.getElementById('hamburger');
  if (!menu || !hamburger) return;
  var isOpen = !menu.classList.contains('hidden');
  menu.classList.toggle('hidden');
  hamburger.setAttribute('aria-expanded', String(!isOpen));
  var iconOpen = document.getElementById('hamburger-icon-open');
  var iconClose = document.getElementById('hamburger-icon-close');
  if (iconOpen && iconClose) {
    iconOpen.classList.toggle('hidden', !isOpen);
    iconClose.classList.toggle('hidden', isOpen);
  }
}
