// Create the dev sync's MongoDB user on a freshly initialised database.
//
// /data/db is empty, so the official image runs this file from
// docker-entrypoint-initdb.d inside a temporary, unauthenticated mongod. The
// credential comes from the same LOCAL_MONGODB_URI the sync connects with, so
// the user and the credential the sync presents cannot drift apart. A wipe
// re-runs the init, which is why a clean tree does not come back "without the
// rosso user" and fail later with "Authentication failed.".
//
// This is an init, not a password-rotation job: it only runs when /data/db is
// empty. Rotating the password on an existing database needs an explicit
// updateUser.

const uri = process.env.LOCAL_MONGODB_URI;
if (!uri) {
  throw new Error(
    "LOCAL_MONGODB_URI is required so a fresh dev database gets the sync's user"
  );
}

let parsed;
try {
  parsed = new URL(uri);
} catch (e) {
  throw new Error("LOCAL_MONGODB_URI is not a valid MongoDB URI");
}

const username = decodeURIComponent(parsed.username);
const password = decodeURIComponent(parsed.password);
const authSource = parsed.searchParams.get("authSource") || "admin";

if (!username || !password) {
  throw new Error(
    "LOCAL_MONGODB_URI must carry the sync user and password"
  );
}
if (authSource !== "admin") {
  throw new Error(
    "LOCAL_MONGODB_URI must use authSource=admin for the dev sync user"
  );
}

const admin = db.getSiblingDB("admin");
const roles = [{ role: "root", db: "admin" }];

if (admin.getUser(username)) {
  admin.updateUser(username, { pwd: password, roles: roles });
  print("mongo-init: updated user " + username + " in admin");
} else {
  admin.createUser({ user: username, pwd: password, roles: roles });
  print("mongo-init: created user " + username + " in admin");
}
