/* =============================================================
   Weather Lookup — app.js
   Asks wttr.in for the weather (no API key required) through the
   http reagent the manifest depends on.
   ============================================================= */

// ── DOM refs ────────────────────────────────────────────────
const input       = document.getElementById('city-input');
const searchBtn   = document.getElementById('search-btn');
const retryBtn    = document.getElementById('retry-btn');
const loading     = document.getElementById('loading');
const errorState  = document.getElementById('error-state');
const errorMsg    = document.getElementById('error-msg');
const weatherCard = document.getElementById('weather-card');
const promptState = document.getElementById('prompt-state');

// Weather card fields
const elCity      = document.getElementById('city-name');
const elCountry   = document.getElementById('country-name');
const elEmoji     = document.getElementById('weather-emoji');
const elDesc      = document.getElementById('weather-desc');
const elTempC     = document.getElementById('temp-c');
const elTempF     = document.getElementById('temp-f');
const elFeels     = document.getElementById('feels-like');
const elHumidity  = document.getElementById('humidity');
const elWind      = document.getElementById('wind');
const elUpdated   = document.getElementById('last-updated');

// ── State ────────────────────────────────────────────────────
let lastCity = '';

// ── Weather emoji mapping ───────────────────────────────────
/**
 * Map a wttr.in weather description string to a relevant emoji.
 * Tries to match keywords in order from most-specific to generic.
 */
function getWeatherEmoji(desc) {
  const d = (desc || '').toLowerCase();

  if (d.includes('thunder') || d.includes('storm')) return '⛈️';
  if (d.includes('tornado'))                         return '🌪️';
  if (d.includes('blizzard'))                        return '🌨️';
  if (d.includes('snow') || d.includes('sleet'))     return '❄️';
  if (d.includes('hail') || d.includes('ice'))       return '🧊';
  if (d.includes('freezing'))                        return '🥶';
  if (d.includes('heavy rain') || d.includes('downpour')) return '🌧️';
  if (d.includes('drizzle') || d.includes('light rain')) return '🌦️';
  if (d.includes('rain') || d.includes('shower'))    return '🌧️';
  if (d.includes('fog') || d.includes('mist') || d.includes('haze')) return '🌫️';
  if (d.includes('overcast'))                        return '☁️';
  if (d.includes('cloudy') && d.includes('partly'))  return '⛅';
  if (d.includes('cloudy'))                          return '🌥️';
  if (d.includes('sunny') || d.includes('clear'))    return '☀️';
  if (d.includes('wind') || d.includes('breezy'))    return '💨';
  if (d.includes('hot'))                             return '🌡️';

  // Fallback
  return '🌤️';
}

// ── UI state helpers ─────────────────────────────────────────
function showOnly(id) {
  const panels = ['loading', 'error-state', 'weather-card', 'prompt-state'];
  panels.forEach(p => {
    const el = document.getElementById(p);
    if (p === id) {
      el.classList.remove('hidden');
    } else {
      el.classList.add('hidden');
    }
  });
}

function setSearching(active) {
  searchBtn.disabled = active;
  input.disabled = active;
  searchBtn.querySelector('.btn-icon').textContent = active ? '…' : '→';
}

// ── Core fetch ───────────────────────────────────────────────
function notFound() {
  return new Error(`🌍 Could not find weather for "${lastCity}". Check the spelling and try again.`);
}

/**
 * The forecast in the http reagent's answer to `api#fetch`, its result's
 * JSON form: `{ok: response}`, the body as padded base64, or
 * `{err: failure}`, one of `{status: n}`, `{refused: sentence}` and
 * `{failed: sentence}`. Throws the sentence the page shows otherwise.
 */
function forecastOf(answer) {
  if ('err' in answer) {
    const failure = answer.err;
    if (failure.status === 404) throw notFound();
    if ('status' in failure) throw new Error(`HTTP ${failure.status}: Could not fetch weather data.`);
    if ('failed' in failure) throw new Error('Unable to connect to the weather service. Check your internet connection.');
    throw new Error(failure.refused);
  }

  const res = answer.ok;
  const body = new TextDecoder().decode(Uint8Array.from(atob(res.body), c => c.charCodeAt(0)));
  // A place wttr.in does not know is answered 404, or 500 saying so.
  if (res.status === 404 || (res.status === 500 && body.startsWith('location not found'))) throw notFound();
  if (res.status < 200 || res.status > 299) {
    throw new Error(`HTTP ${res.status}: Could not fetch weather data.`);
  }
  if (res.truncated) throw new Error('The weather service answered more than could be read.');

  return JSON.parse(body);
}

async function fetchWeather(city) {
  if (!city || !city.trim()) {
    input.focus();
    return;
  }

  lastCity = city.trim();
  setSearching(true);
  showOnly('loading');

  try {
    const encoded = encodeURIComponent(lastCity);
    const url = `https://wttr.in/${encoded}?format=j1`;

    const answer = await cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url });
    const data = forecastOf(answer);

    // Validate response shape
    if (!data || !data.current_condition || !data.current_condition[0]) {
      throw notFound();
    }

    renderWeather(data);
    showOnly('weather-card');

  } catch (err) {
    // CYFR's own refusal (a CyfrError, the person's no among them) and
    // forecastOf's failures carry the sentence to show.
    errorMsg.textContent = err.message || 'Something went wrong. Please try again.';
    showOnly('error-state');
  } finally {
    setSearching(false);
  }
}

// ── Render weather data ──────────────────────────────────────
function renderWeather(data) {
  const cc = data.current_condition[0];
  const area = data.nearest_area ? data.nearest_area[0] : null;

  const desc       = cc.weatherDesc?.[0]?.value   || 'Unknown';
  const tempC      = cc.temp_C                     || '—';
  const tempF      = cc.temp_F                     || '—';
  const feelsC     = cc.FeelsLikeC                 || '—';
  const feelsF     = cc.FeelsLikeF                 || '—';
  const humidity   = cc.humidity                   || '—';
  const windKmph   = cc.windspeedKmph              || '—';
  // The result is titled with the place the weather is of, which the service
  // can match to another than the one typed: what was typed is then beside it.
  // An answer that names no town is titled with what it does name.
  const named      = [area?.areaName?.[0]?.value, area?.country?.[0]?.value].filter(Boolean);
  const place      = named.join(', ')              || lastCity;
  const asTyped    = [named[0], place].some(name => name?.toLowerCase() === lastCity.toLowerCase());

  elEmoji.textContent    = getWeatherEmoji(desc);
  elDesc.textContent     = desc;
  elCity.textContent     = place;
  elCountry.textContent  = asTyped ? '' : `You typed “${lastCity}”`;
  elTempC.textContent    = `${tempC}°C`;
  elTempF.textContent    = `${tempF}°F`;
  elFeels.textContent    = `${feelsC}°C / ${feelsF}°F`;
  elHumidity.textContent = `${humidity}%`;
  elWind.textContent     = `${windKmph} km/h`;
  elUpdated.textContent  = `Updated at ${new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}`;
}

// ── Event listeners ──────────────────────────────────────────
searchBtn.addEventListener('click', () => fetchWeather(input.value));

input.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') fetchWeather(input.value);
});

retryBtn.addEventListener('click', () => {
  if (lastCity) {
    input.value = lastCity;
    fetchWeather(lastCity);
  } else {
    showOnly('prompt-state');
    input.focus();
  }
});

// ── Init ─────────────────────────────────────────────────────
cyfr.ready();
input.focus();
showOnly('prompt-state');
