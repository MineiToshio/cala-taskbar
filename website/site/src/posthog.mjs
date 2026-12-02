// Serialized into the document head so even a click during startup can be sent.
function startAnalytics(apiKey) {
  const distinctId = crypto.randomUUID();
  const publicPath = pathname => pathname.replace(/(?:\/index\.html)?\/*$/, '/');
  const referrer = document.referrer ? new URL(document.referrer) : null;
  // The static locale redirect uses a new document. Treat its own root as direct.
  const referrerOrigin = referrer && /^https?:$/.test(referrer.protocol) &&
    !(referrer.origin === location.origin && publicPath(referrer.pathname) === '/')
    ? referrer.origin : '$direct';

  function capture(event, properties) {
    const pathname = publicPath(location.pathname);
    void fetch('/ingest/i/v0/e/', {
      method: 'POST',
      credentials: 'omit',
      referrerPolicy: 'no-referrer',
      keepalive: true,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        api_key: apiKey,
        event,
        distinct_id: distinctId,
        properties: {
          $current_url: location.origin + pathname,
          $pathname: pathname,
          $referrer: referrerOrigin,
          $process_person_profile: false,
          ...properties,
        },
      }),
    }).catch(() => {});
  }

  document.addEventListener('click', event => {
    const link = event.target.closest?.('[data-download]');
    if (link) capture('download_clicked', {
      locale: document.documentElement.lang,
      placement: link.closest('section[id]')?.id,
    });
  }, { capture: true });
  capture('$pageview');
}

export function analyticsScript(key) {
  const safeKey = JSON.stringify(key).replaceAll('<', '\\u003c');
  return `(${startAnalytics.toString()})(${safeKey});`;
}
