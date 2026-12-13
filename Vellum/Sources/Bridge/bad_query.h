#ifndef bad_query_h
#define bad_query_h

#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>

int64_t bad_query(char* path, bool create, char *group_identifier, bool is_group);
int bad_query_last_errno(void);
char *bad_query_list(char *path, int64_t max_inode);
void bad_query_release(int64_t handle);

/// 本机解析某个 bundle id 的容器绝对路径（不需要配对/隧道）。
/// 抄的是 3105 的做法：直接问 containermanagerd 要容器对象，再读它的路径。
/// out_path 由调用方提供；成功返回 0，失败返回负数并把 errno 留在
/// bad_query_last_errno()。
int bad_query_lookup_container(const char *bundle_id, char *out_path, int out_len);

#endif
