#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "moonbit.h"

typedef struct sqlite3 sqlite3;
static sqlite3 *inventory_database;
static int (*inventory_open)(const char *, sqlite3 **);
static int (*inventory_exec)(sqlite3 *, const char *, int (*)(void *, int, char **, char **), void *, char **);
static int (*inventory_close)(sqlite3 *);

struct inventory_output {
  char *data;
  size_t size;
};

static int inventory_row(void *context, int count, char **values, char **names) {
  struct inventory_output *output = context;
  (void)names;
  for (int column = 0; column < count; column++) {
    const char *value = values[column] ? values[column] : "";
    size_t size = strlen(value);
    if (output->size + size + 1 > 300000) return 1;
    memcpy(output->data + output->size, value, size);
    output->size += size;
    output->data[output->size++] = column + 1 == count ? '\n' : '\t';
  }
  return 0;
}

int moon_s3_inventory_open(moonbit_bytes_t path) {
  void *library = dlopen("libsqlite3.so.0", RTLD_NOW | RTLD_LOCAL);
  if (!library) return -1;
  inventory_open = dlsym(library, "sqlite3_open");
  inventory_exec = dlsym(library, "sqlite3_exec");
  inventory_close = dlsym(library, "sqlite3_close");
  if (!inventory_open || !inventory_exec || !inventory_close) return -1;
  return inventory_open((const char *)path, &inventory_database);
}

moonbit_bytes_t moon_s3_inventory_query(moonbit_bytes_t sql) {
  struct inventory_output output = {malloc(300000), 0};
  if (!output.data) return moonbit_make_bytes(1, '!');
  int status = inventory_exec(inventory_database, (const char *)sql, inventory_row, &output, NULL);
  moonbit_bytes_t result = status == 0 ? moonbit_make_bytes_raw((int32_t)output.size) : moonbit_make_bytes(1, '!');
  if (status == 0) memcpy(result, output.data, output.size);
  free(output.data);
  return result;
}

void moon_s3_inventory_close(void) {
  if (inventory_database) inventory_close(inventory_database);
  inventory_database = NULL;
}
