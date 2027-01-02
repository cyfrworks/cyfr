-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- As the home opens it looks at which addresses somebody is signed in, and ends
-- what is at one it does not have any more. A session keeps its row once it has
-- ended, so what that costs is held to those that have not.
CREATE INDEX sanctum_sessions_going_on ON sanctum_sessions (address) WHERE ended = 0;
