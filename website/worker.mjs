// Answers requests for parts of the film. Safari plays no film without them, and Cloudflare sends a
// static file only as a whole.

const LARGEST_PART = 4 * 1024 * 1024; // The browser asks for the rest itself.

let film; // Kept in memory for the requests that follow.

async function load(env, url) {
  const file = await env.ASSETS.fetch(url);
  return { headers: file.headers, bytes: await file.arrayBuffer() };
}

export default {
  async fetch(request, env) {
    const [, from, to] = /^bytes=(\d*)-(\d*)$/.exec(request.headers.get("Range")) || [];
    if (!from && !to) return env.ASSETS.fetch(request);

    film ||= await load(env, request.url);
    const size = film.bytes.byteLength;
    const headers = new Headers(film.headers);
    const known = request.headers.get("If-Range");
    if (known && known !== headers.get("ETag")) return env.ASSETS.fetch(request);

    // `bytes=-500` asks for the last 500 bytes.
    const start = from ? Number(from) : Math.max(0, size - Number(to));
    const end = Math.min(from && to ? Number(to) : size - 1, start + LARGEST_PART - 1, size - 1);
    if (start > end) {
      headers.set("Content-Range", `bytes */${size}`);
      return new Response(null, { status: 416, headers });
    }
    headers.set("Content-Range", `bytes ${start}-${end}/${size}`);
    return new Response(film.bytes.slice(start, end + 1), { status: 206, headers });
  },
};
