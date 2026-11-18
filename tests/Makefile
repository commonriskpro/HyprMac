CC ?= clang
CFLAGS ?= -Wall -Wextra -Werror -O2 -std=c11
FRAMEWORKS = -framework CoreGraphics -framework CoreFoundation

TARGET = test_ipc

all: $(TARGET)
	@/usr/bin/xattr -d com.apple.quarantine $(TARGET) 2>/dev/null || true
	@/usr/bin/codesign -s - --force $(TARGET)

$(TARGET): test_ipc.c ../native/shared/protocol.h
	$(CC) $(CFLAGS) $(FRAMEWORKS) -o $@ test_ipc.c

clean:
	[ ! -f $(TARGET) ] || rm $(TARGET)

.PHONY: all clean
