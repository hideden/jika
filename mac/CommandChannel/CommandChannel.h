#pragma once
#include <sys/socket.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>

// Only the first byte of a connection carries ancillary data. A send request
// transfers the very descriptor opened by the CLI, never a path for the GUI to open.
enum { JikaMCP = 'M', JikaSend = 'S', JikaList = 'L', JikaOpen = 'O', JikaBrowser = 'B', JikaNotify = 'N', JikaNotification = 'A' };

static inline int jika_send_mode(int socket, char mode, int file) {
    struct iovec iov = { &mode, 1 };
    struct msghdr msg = {0};
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    union { struct cmsghdr align; char data[CMSG_SPACE(sizeof(int))]; } control = {0};
    if (file >= 0) {
        msg.msg_control = control.data;
        msg.msg_controllen = sizeof(control.data);
        struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
        header->cmsg_level = SOL_SOCKET;
        header->cmsg_type = SCM_RIGHTS;
        header->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(header), &file, sizeof(file));
    }
    ssize_t count;
    do { count = sendmsg(socket, &msg, 0); } while (count < 0 && errno == EINTR);
    return count == 1 ? 0 : -1;
}

static inline int jika_receive_mode(int socket, int *file) {
    char mode = 0;
    struct iovec iov = { &mode, 1 };
    struct msghdr msg = {0};
    union { struct cmsghdr align; char data[CMSG_SPACE(sizeof(int) * 16)]; } control;
    msg.msg_control = control.data;
    msg.msg_controllen = sizeof(control.data);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    ssize_t count;
    do { count = recvmsg(socket, &msg, 0); } while (count < 0 && errno == EINTR);
    *file = -1;
    if (count != 1) return -1;
    int invalid = (msg.msg_flags & MSG_CTRUNC) != 0;
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&msg); h; h = CMSG_NXTHDR(&msg,h)) {
        if (h->cmsg_level != SOL_SOCKET || h->cmsg_type != SCM_RIGHTS) { invalid = 1; continue; }
        size_t bytes = h->cmsg_len - CMSG_LEN(0);
        for (size_t off = 0; off + sizeof(int) <= bytes; off += sizeof(int)) {
            int fd;
            memcpy(&fd, CMSG_DATA(h) + off, sizeof(fd));
            if (*file >= 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) { close(fd); invalid = 1; }
            else *file = fd;
        }
    }
    if (!invalid && (((mode == JikaMCP || mode == JikaList || mode == JikaBrowser || mode == JikaNotify || mode == JikaNotification) && *file < 0) ||
                     ((mode == JikaSend || mode == JikaOpen) && *file >= 0))) return mode;
    if (*file >= 0) { close(*file); *file = -1; }
    return -1;
}
