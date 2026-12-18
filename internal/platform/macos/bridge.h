#include <stddef.h>
#include <stdint.h>
int cv_start_background_app(void);
void cv_service_app_events(void);
char *cv_monitors(void);
char *cv_windows(int active);
typedef struct { int x, y, width, height; } cv_capture_rect;
typedef struct { cv_capture_rect bounds; char text[257]; } cv_video_line;
int cv_video_text(const unsigned char *pixels, int width, int height, int stride, cv_video_line *lines, int capacity);
int cv_insertion_point(int pid, cv_capture_rect expected, int timeout_ms, int *x, int *y);
int cv_capture(uint32_t display, cv_capture_rect expected, cv_capture_rect region, int timeout_ms, unsigned char *rgba, size_t length, char **error);
int cv_capture_window(uint32_t window, int pid, cv_capture_rect bounds, int timeout_ms, unsigned char *rgba, size_t length, char **error);
int cv_stream_authorized(void);
void *cv_stream_start(uint32_t display, cv_capture_rect expected);
int64_t cv_stream_revision(void *token);
int64_t cv_stream_copy(void *token, unsigned char *rgba, size_t length, int stride);
int64_t cv_stream_crop(void *token, cv_capture_rect region, unsigned char *rgba, size_t length, int stride);
void cv_stream_close(void *token);
int cv_event(int kind, double x, double y, int delta, int horizontal, uint32_t window, int pid, char **error);
int cv_focus(uint32_t window, char **error);

int cv_button(int button,int phase,double x,double y,int count,char **error);
int cv_key(uint16_t code,int down,uint64_t flags,char **error);
int cv_unicode(const uint16_t *units,int length,int down,char **error);

// All flags are normalized 0/1; tri-state session fields use -1 for unknown.
typedef struct {
 int accessibility_permission;
 int post_event_permission;
 int screen_capture_permission;
 int session_available;
 int on_console;
 int login_done;
 int screen_locked;
 int lock_indicator_present;
 int session_uid_known;
 unsigned int session_uid;
 unsigned int effective_uid;
} cv_permission_state;
void cv_read_permissions(cv_permission_state *state);
void cv_read_action_permissions(cv_permission_state *state, int post_events);
void cv_request_accessibility(void);
char *cv_process_identity(void);

void cv_request_screen_capture(void);

const char *cv_permission_failure(const cv_permission_state *state,int checks);

int cv_launch(const char *process, const char *url, char **error);

char *cv_cursor(void);

int cv_process_matches(int pid, const char *raw, const char *expected, char **error);

int cv_executable_copy_matches(const char *raw, const char *expected);
char *cv_ui_snapshot(uint32_t window,int max_nodes,int timeout_ms);
int cv_ui_fill(uint32_t window,const char *expected,const char *text,int timeout_ms,void *cancel,char **error);

void *cv_ui_cancel_new(void);
void cv_ui_cancel(void *cancel);

char *cv_ui_controls(uint32_t window,int max_nodes,int timeout_ms);
char *cv_ui_context(uint32_t window);
int cv_ui_validate(uint32_t window,const char *expected_json,double x,double y,int timeout_ms,char **error);
