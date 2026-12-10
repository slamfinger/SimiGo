#ifdef _WIN32
// Windows has no sqlite3.h in the compiler's search path; the vendored header
// declares the same API that winsqlite3.dll exports. Copying it here keeps the
// build independent of the MSVC/SDK include environment.
#include "sqlite3.h"
#else
#include <sqlite3.h>
#endif
