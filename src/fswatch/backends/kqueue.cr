# fswatch.cr — macOS/*BSD backend: kqueue EVFILT_VNODE.
#
# Verified on macOS 26 (arm64). The kernel model shapes everything
# below:
#   * a directory's NOTE_WRITE carries NO child name — child
#     Created/Deleted events are synthesized by diffing the directory
#     listing on every NOTE_WRITE (libfswatch's kqueue approach);
#   * recursion keeps the watch set in step: a runtime-created
#     directory is armed AND its descent reported, closing the arming
#     race for rapid mkdir bursts (inotify's add_discovered trade);
#   * a file's own watch reports Modified/Attrib/Deleted exactly, but
#     only files the diff armed at birth — pre-existing files are
#     directory-level signals only (no per-child events).

{% if flag?(:darwin) || flag?(:freebsd) || flag?(:openbsd) || flag?(:netbsd) %}
  # The stdlib already binds kqueue(2)/kevent(2) in LibC on every
  # kqueue platform (lib_c/*/c/sys/event.cr, with Kevent/Timespec
  # structs) — redeclaring them in a private lib is a hard Crystal
  # "fun redefinition with different signature" error, so this
  # backend rides LibC. The aliases paper over the Kevent/KEvent
  # naming and keep the class's identifiers below unchanged.
  alias KEvent = LibC::Kevent
  alias KQTimespec = LibC::Timespec
{% end %}

module FSWatch
  {% if flag?(:darwin) || flag?(:freebsd) || flag?(:openbsd) || flag?(:netbsd) %}
    class Kqueue < Backend
      EV_ADD      =  0x1_u16
      EV_DELETE   =  0x2_u16
      EV_CLEAR    = 0x20_u16
      EV_ERROR    = 0x4000_u16
      EVFILT_VNODE = -4_i16

      NOTE_DELETE = 0x1_u32
      NOTE_WRITE  = 0x2_u32
      NOTE_EXTEND = 0x4_u32
      NOTE_ATTRIB = 0x8_u32
      NOTE_LINK   = 0x10_u32
      NOTE_RENAME = 0x20_u32
      NOTE_REVOKE = 0x40_u32
      NOTE_ALL    = NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB |
                    NOTE_LINK | NOTE_RENAME | NOTE_REVOKE

      # O_EVFLAG differs per BSD (darwin 0x2000, freebsd 0x8000); the
      # fd is never read — kevent(2) is the interface — so the flag is
      # advisory. Fall back to O_RDONLY where unknown.
      O_EVFLAG = {% if flag?(:darwin) %}
        0x2000
      {% elsif flag?(:freebsd) %}
        0x8000
      {% else %}
        0x0
      {% end %}

      STOP_CADENCE = 0.5.seconds

      @kq : Int32
      @fd_paths = {} of Int32 => String
      @path_fds = {} of String => Int32
      # Per watched directory: the child names seen at the last diff —
      # NOTE_WRITE names no child, so Created/Deleted for children are
      # synthesized by diffing against this (libfswatch's approach).
      @children = {} of String => Array(String)
      @skip : (String -> Bool)?
      @stopped = Atomic(Bool).new(false)
      # A zeroed timespec: kevent as a pure drain call.
      @zero_timeout = KQTimespec.new(tv_sec: 0, tv_nsec: 0)

      def initialize(@recursive : Bool, interval : Time::Span? = nil,
                     skip : (String -> Bool)? = nil, &@emit : Event ->)
        @skip = skip
        kq = sys_kqueue
        raise IO::Error.new("kqueue(2) failed") if kq < 0
        @kq = kq
        # No IO::FileDescriptor wrapper: its constructor probes the fd
        # type with fcntl(F_GETFL), which fails ENOTTY on kqueue
        # descriptors (macOS 26), and the wrapper itself is never read —
        # kevent(2) is the interface. The raw fd closes in #run's
        # ensure; nothing else touches it.
      end

      def add(path : String, report : Bool = false) : Nil
        return if @path_fds.has_key?(path)
        fd = sys_open(path)
        return if fd < 0
        change = KEvent.new
        change.ident = fd.to_u64
        change.filter = EVFILT_VNODE
        change.flags = EV_ADD | EV_CLEAR
        change.fflags = NOTE_ALL
        if LibC.kevent(@kq, pointerof(change), 1, nil, 0, nil) < 0
          sys_close(fd)
          return
        end
        @fd_paths[fd] = path
        @path_fds[path] = fd
        return unless directory?(path)
        # Seed the diff baseline before descent so the first NOTE_WRITE
        # diffs against the armed state (no spurious Created burst).
        seed_children(path)
        return unless @recursive
        begin
          Dir.each_child(path) do |name|
            child = File.join(path, name)
            # A directory discovered at RUNTIME (the diff's created
            # branch): the descent also reports the children it finds
            # — the arming-race closer, the same trade as inotify's
            # add_discovered (children born between the mkdir and the
            # arming get no kernel event; rare duplicates beat a
            # missing file).
            if report
              flags = Event::Flag::Created
              flags |= Event::Flag::IsDir if directory?(child)
              emit Event.new(child, flags)
            end
            next if @skip.try &.call(child)
            add(child, report) if directory?(child)
          end
        rescue File::NotFoundError | File::AccessDeniedError
        end
      end

      def remove(path : String) : Nil
        if (fd = @path_fds.delete(path))
          @fd_paths.delete(fd)
          change = KEvent.new
          change.ident = fd.to_u64
          change.filter = EVFILT_VNODE
          change.flags = EV_DELETE
          LibC.kevent(@kq, pointerof(change), 1, nil, 0, nil)
          sys_close(fd)
        end
        @children.delete(path)
        prefix = path.ends_with?(File::SEPARATOR) ? path : path + File::SEPARATOR
        @path_fds.keys.select(&.starts_with?(prefix)).each do |sub|
          remove(sub)
        end
        @children.keys.select(&.starts_with?(prefix)).each do |sub|
          @children.delete(sub)
        end
      end

      def run : Nil
        events = StaticArray(KEvent, 64).new { KEvent.new }
        loop do
          break if @stopped.get
          # Modern Crystal has no IO#wait_readable (the new event loops
          # keep it event-loop-side), and kevent(2) with a timeout would
          # block the whole single-threaded scheduler — so drain with a
          # zero timeout at STOP_CADENCE and sleep between rounds: the
          # poll backend's latency model (see the file header).
          sleep STOP_CADENCE
          break if @stopped.get
          loop do
            n = LibC.kevent(@kq, nil, 0, events.to_unsafe, events.size,
                            pointerof(@zero_timeout))
            break if @stopped.get || n <= 0
            n.times { |i| dispatch(events[i]) }
            break if n < events.size # queue drained
          end
        end
      ensure
        @fd_paths.each_key { |fd| sys_close(fd) }
        @fd_paths.clear
        @path_fds.clear
        sys_close(@kq)
      end

      def stop : Nil
        @stopped.set(true)
      end

      # --- internals --------------------------------------------------

      # kqueue(2): darwin's LibC binds plain kqueue(), the BSDs bind
      # kqueue1(flags); open(2)/close(2) are LibC's own everywhere.
      private def sys_kqueue : Int32
        {% if flag?(:darwin) %}
          LibC.kqueue.to_i32
        {% else %}
          LibC.kqueue1(0)
        {% end %}
      end

      private def sys_open(path : String) : Int32
        LibC.open(path, O_EVFLAG).to_i32
      end

      private def sys_close(fd : Int32) : Nil
        LibC.close(fd)
      end

      private def dispatch(ev : KEvent) : Nil
        return unless (path = @fd_paths[ev.ident.to_i32]?)
        fflags = ev.fflags
        return if fflags.zero? || (ev.flags & EV_ERROR) != 0

        flags = Event::Flag::None
        flags |= Event::Flag::Deleted if fflags & NOTE_DELETE != 0
        flags |= Event::Flag::Modified if (fflags & NOTE_WRITE) != 0 ||
                                          (fflags & NOTE_EXTEND) != 0
        flags |= Event::Flag::Attrib if fflags & NOTE_ATTRIB != 0
        flags |= Event::Flag::SelfRemoved if (fflags & NOTE_RENAME) != 0 ||
                                             (fflags & NOTE_REVOKE) != 0
        if directory?(path)
          flags |= Event::Flag::IsDir
          # Coarse (see the file header): a directory event with no
          # child name — the tree-level signal poll/notify users get.
        end

        if fflags & (NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE) != 0
          remove(path)
        elsif @recursive && (fflags & NOTE_WRITE) != 0 && directory?(path)
          rescan(path) # arm watches for directories born under `path`
        end
        emit Event.new(path, flags) unless flags.none?
      end

      private def rescan(path : String) : Nil
        begin
          now = Dir.children(path)
        rescue File::NotFoundError | File::AccessDeniedError
          return
        end
        now = now.reject { |name| @skip.try &.call(File.join(path, name)) }
        before = @children.fetch(path) { seed_children(path) }
        @children[path] = now
        # Children born since the last diff: emit Created and arm them
        # (files too — a content write must reach their own watch;
        # discovered directories report their own descent, closing the
        # arming race).
        (now - before).each do |name|
          child = File.join(path, name)
          flags = Event::Flag::Created
          flags |= Event::Flag::IsDir if directory?(child)
          add(child, report: directory?(child))
          emit Event.new(child, flags)
        end
        # Children gone: emit Deleted (the parent diff is their only
        # eulogy — their own watches are being torn down here).
        (before - now).each do |name|
          child = File.join(path, name)
          flags = Event::Flag::Deleted
          flags |= Event::Flag::IsDir if @children.has_key?(child) || directory?(child)
          remove(child)
          emit Event.new(child, flags)
        end
      end

      # The diff baseline: the filtered child listing of a freshly
      # armed directory (empty when unreadable).
      private def seed_children(path : String) : Array(String)
        listing = begin
          Dir.children(path)
        rescue File::NotFoundError | File::AccessDeniedError
          [] of String
        end
        listing = listing.reject { |name| @skip.try &.call(File.join(path, name)) }
        @children[path] = listing
        listing
      end

      private def directory?(path : String) : Bool
        if (info = File.info?(path, follow_symlinks: false))
          info.type.directory?
        else
          false
        end
      rescue File::AccessDeniedError
        false
      end
    end
  {% end %}
end
