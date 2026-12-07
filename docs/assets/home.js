(() => {
  const examples = [
    "Let's keep the morning free for the proposal. We can catch up after lunch.",
    "Hi Anna, thanks for the update. Thursday works for me. See you at ten!",
    "An idea for the weekend: take the early train, find a quiet café, and leave the afternoon open."
  ];
  let current = 0;
  const sampleButton = document.getElementById('sample-button');
  const sampleText = document.getElementById('sample-text');
  if (sampleButton && sampleText) {
    sampleButton.addEventListener('click', () => {
      current = (current + 1) % examples.length;
      sampleText.textContent = examples[current];
    });
  }
  const cloudPrice = document.getElementById('cloud-price');
  const cloudPeriod = document.getElementById('cloud-period');
  const billingNote = document.getElementById('billing-note');
  if (cloudPrice && cloudPeriod && billingNote) {
    document.querySelectorAll('[data-billing]').forEach(button => {
      button.addEventListener('click', () => {
        const annual = button.dataset.billing === 'annual';
        document.querySelectorAll('[data-billing]').forEach(item => item.setAttribute('aria-pressed', String(item === button)));
        cloudPrice.textContent = annual ? 'US$40' : 'US$4';
        cloudPeriod.textContent = annual ? ' / year' : ' / month';
        billingNote.textContent = annual ? 'Billed yearly. VAT included. Save US$8 versus monthly.' : 'Billed monthly. VAT included.';
      });
    });
  }
  const cloudCta = document.getElementById('cloud-cta');
  const getCloud = document.getElementById('get-cloud');
  if (cloudCta && getCloud) {
    cloudCta.addEventListener('click', () => {
      getCloud.open = true;
    });
  }

  const copyText = async text => {
    if (navigator.clipboard && window.isSecureContext) {
      await navigator.clipboard.writeText(text);
      return;
    }
    const helper = document.createElement('textarea');
    helper.value = text;
    helper.setAttribute('readonly', '');
    helper.style.position = 'fixed';
    helper.style.opacity = '0';
    document.body.appendChild(helper);
    helper.select();
    let ok = false;
    try {
      ok = document.execCommand('copy');
    } finally {
      document.body.removeChild(helper);
    }
    if (!ok) {
      throw new Error('Copy command failed');
    }
  };

  document.querySelectorAll('[data-copy-target]').forEach(button => {
    const target = document.getElementById(button.dataset.copyTarget);
    if (!target) {
      return;
    }
    const status = button.parentElement?.querySelector('[data-copy-status]');
    let statusTimer = null;
    let resetTimer = null;
    button.hidden = false;
    button.addEventListener('click', async () => {
      const text = target.textContent.trim();
      try {
        await copyText(text);
        button.textContent = 'Copied';
        button.dataset.copied = 'true';
        if (statusTimer) {
          window.clearTimeout(statusTimer);
          statusTimer = null;
        }
        if (status) {
          status.textContent = '';
          statusTimer = window.setTimeout(() => {
            status.textContent = 'Copied Homebrew command to clipboard.';
            statusTimer = null;
          }, 10);
        }
        if (resetTimer) {
          window.clearTimeout(resetTimer);
        }
        resetTimer = window.setTimeout(() => {
          button.textContent = 'Copy';
          delete button.dataset.copied;
          if (statusTimer) {
            window.clearTimeout(statusTimer);
            statusTimer = null;
          }
          if (status) {
            status.textContent = '';
          }
          resetTimer = null;
        }, 2000);
      } catch {
        if (statusTimer) {
          window.clearTimeout(statusTimer);
          statusTimer = null;
        }
        if (status) {
          status.textContent = 'Could not copy automatically. Select the command to copy it.';
        }
      }
    });
  });
})();
