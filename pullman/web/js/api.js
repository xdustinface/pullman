// Where the server's routes start: `/api/` on a board, under the repo's own path when one host serves several.
const API = `${location.pathname.replace(/[^/]*$/, "")}api/`;
