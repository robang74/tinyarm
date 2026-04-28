!(function (t, e) {
  if ('object' === typeof exports && 'object' === typeof module)
    module.exports = e();
  else if ('function' === typeof define && define.amd) define([], e);
  else {
    const r = e();
    for (const n in r) ('object' === typeof exports ? exports : t)[n] = r[n];
  }
})(self, () =>
  (() => {
    'use strict';
    const t = {
        228: (t, e, r) => {
          (r.r(e),
            r.d(e, {
              ADVICE_DONTNEED: () => Ce,
              ADVICE_NOREUSE: () => ge,
              ADVICE_NORMAL: () => Ie,
              ADVICE_RANDOM: () => ye,
              ADVICE_SEQUENTIAL: () => Ae,
              ADVICE_WILLNEED: () => De,
              CLOCKID_MONOTONIC: () => o,
              CLOCKID_PROCESS_CPUTIME_ID: () => f,
              CLOCKID_REALTIME: () => _,
              CLOCKID_THREAD_CPUTIME_ID: () => R,
              Ciovec: () => Re,
              Dirent: () => pe,
              ERRNO_2BIG: () => a,
              ERRNO_ACCES: () => E,
              ERRNO_ADDRINUSE: () => u,
              ERRNO_ADDRNOTAVAIL: () => d,
              ERRNO_AFNOSUPPORT: () => N,
              ERRNO_AGAIN: () => O,
              ERRNO_ALREADY: () => c,
              ERRNO_BADF: () => S,
              ERRNO_BADMSG: () => h,
              ERRNO_BUSY: () => T,
              ERRNO_CANCELED: () => p,
              ERRNO_CHILD: () => I,
              ERRNO_CONNABORTED: () => A,
              ERRNO_CONNREFUSED: () => y,
              ERRNO_CONNRESET: () => D,
              ERRNO_DEADLK: () => C,
              ERRNO_DESTADDRREQ: () => g,
              ERRNO_DOM: () => L,
              ERRNO_DQUOT: () => U,
              ERRNO_EXIST: () => w,
              ERRNO_FAULT: () => F,
              ERRNO_FBIG: () => b,
              ERRNO_HOSTUNREACH: () => m,
              ERRNO_IDRM: () => P,
              ERRNO_ILSEQ: () => G,
              ERRNO_INPROGRESS: () => B,
              ERRNO_INTR: () => x,
              ERRNO_INVAL: () => H,
              ERRNO_IO: () => Y,
              ERRNO_ISCONN: () => M,
              ERRNO_ISDIR: () => k,
              ERRNO_LOOP: () => V,
              ERRNO_MFILE: () => v,
              ERRNO_MLINK: () => W,
              ERRNO_MSGSIZE: () => K,
              ERRNO_MULTIHOP: () => j,
              ERRNO_NAMETOOLONG: () => z,
              ERRNO_NETDOWN: () => X,
              ERRNO_NETRESET: () => Q,
              ERRNO_NETUNREACH: () => Z,
              ERRNO_NFILE: () => q,
              ERRNO_NOBUFS: () => J,
              ERRNO_NODEV: () => $,
              ERRNO_NOENT: () => tt,
              ERRNO_NOEXEC: () => et,
              ERRNO_NOLCK: () => rt,
              ERRNO_NOLINK: () => nt,
              ERRNO_NOMEM: () => st,
              ERRNO_NOMSG: () => it,
              ERRNO_NOPROTOOPT: () => _t,
              ERRNO_NOSPC: () => ot,
              ERRNO_NOSYS: () => ft,
              ERRNO_NOTCAPABLE: () => bt,
              ERRNO_NOTCONN: () => Rt,
              ERRNO_NOTDIR: () => lt,
              ERRNO_NOTEMPTY: () => at,
              ERRNO_NOTRECOVERABLE: () => Et,
              ERRNO_NOTSOCK: () => ut,
              ERRNO_NOTSUP: () => dt,
              ERRNO_NOTTY: () => Nt,
              ERRNO_NXIO: () => Ot,
              ERRNO_OVERFLOW: () => ct,
              ERRNO_OWNERDEAD: () => St,
              ERRNO_PERM: () => ht,
              ERRNO_PIPE: () => Tt,
              ERRNO_PROTO: () => pt,
              ERRNO_PROTONOSUPPORT: () => It,
              ERRNO_PROTOTYPE: () => At,
              ERRNO_RANGE: () => yt,
              ERRNO_ROFS: () => Dt,
              ERRNO_SPIPE: () => Ct,
              ERRNO_SRCH: () => gt,
              ERRNO_STALE: () => Lt,
              ERRNO_SUCCESS: () => l,
              ERRNO_TIMEDOUT: () => Ut,
              ERRNO_TXTBSY: () => wt,
              ERRNO_XDEV: () => Ft,
              EVENTRWFLAGS_FD_READWRITE_HANGUP: () => je,
              EVENTTYPE_CLOCK: () => ve,
              EVENTTYPE_FD_READ: () => We,
              EVENTTYPE_FD_WRITE: () => Ke,
              Event: () => Qe,
              FDFLAGS_APPEND: () => Le,
              FDFLAGS_DSYNC: () => Ue,
              FDFLAGS_NONBLOCK: () => we,
              FDFLAGS_RSYNC: () => Fe,
              FDFLAGS_SYNC: () => be,
              FD_STDERR: () => i,
              FD_STDIN: () => n,
              FD_STDOUT: () => s,
              FILETYPE_BLOCK_DEVICE: () => de,
              FILETYPE_CHARACTER_DEVICE: () => Ne,
              FILETYPE_DIRECTORY: () => Oe,
              FILETYPE_REGULAR_FILE: () => ce,
              FILETYPE_SOCKET_DGRAM: () => Se,
              FILETYPE_SOCKET_STREAM: () => he,
              FILETYPE_SYMBOLIC_LINK: () => Te,
              FILETYPE_UNKNOWN: () => ue,
              FSTFLAGS_ATIM: () => Pe,
              FSTFLAGS_ATIM_NOW: () => Ge,
              FSTFLAGS_MTIM: () => Be,
              FSTFLAGS_MTIM_NOW: () => xe,
              Fdstat: () => me,
              Filestat: () => Ve,
              Iovec: () => fe,
              OFLAGS_CREAT: () => He,
              OFLAGS_DIRECTORY: () => Ye,
              OFLAGS_EXCL: () => Me,
              OFLAGS_TRUNC: () => ke,
              PREOPENTYPE_DIR: () => br,
              Prestat: () => Pr,
              PrestatDir: () => mr,
              RIFLAGS_RECV_PEEK: () => gr,
              RIFLAGS_RECV_WAITALL: () => Lr,
              RIGHTS_FD_ADVISE: () => Mt,
              RIGHTS_FD_ALLOCATE: () => kt,
              RIGHTS_FD_DATASYNC: () => mt,
              RIGHTS_FD_FDSTAT_SET_FLAGS: () => Bt,
              RIGHTS_FD_FILESTAT_GET: () => te,
              RIGHTS_FD_FILESTAT_SET_SIZE: () => ee,
              RIGHTS_FD_FILESTAT_SET_TIMES: () => re,
              RIGHTS_FD_READ: () => Pt,
              RIGHTS_FD_READDIR: () => zt,
              RIGHTS_FD_SEEK: () => Gt,
              RIGHTS_FD_SYNC: () => xt,
              RIGHTS_FD_TELL: () => Ht,
              RIGHTS_FD_WRITE: () => Yt,
              RIGHTS_PATH_CREATE_DIRECTORY: () => Vt,
              RIGHTS_PATH_CREATE_FILE: () => vt,
              RIGHTS_PATH_FILESTAT_GET: () => qt,
              RIGHTS_PATH_FILESTAT_SET_SIZE: () => Jt,
              RIGHTS_PATH_FILESTAT_SET_TIMES: () => $t,
              RIGHTS_PATH_LINK_SOURCE: () => Wt,
              RIGHTS_PATH_LINK_TARGET: () => Kt,
              RIGHTS_PATH_OPEN: () => jt,
              RIGHTS_PATH_READLINK: () => Xt,
              RIGHTS_PATH_REMOVE_DIRECTORY: () => se,
              RIGHTS_PATH_RENAME_SOURCE: () => Qt,
              RIGHTS_PATH_RENAME_TARGET: () => Zt,
              RIGHTS_PATH_SYMLINK: () => ne,
              RIGHTS_PATH_UNLINK_FILE: () => ie,
              RIGHTS_POLL_FD_READWRITE: () => _e,
              RIGHTS_SOCK_SHUTDOWN: () => oe,
              ROFLAGS_RECV_DATA_TRUNCATED: () => Ur,
              SDFLAGS_RD: () => wr,
              SDFLAGS_WR: () => Fr,
              SIGNAL_ABRT: () => rr,
              SIGNAL_ALRM: () => lr,
              SIGNAL_BUS: () => nr,
              SIGNAL_CHLD: () => Er,
              SIGNAL_CONT: () => ur,
              SIGNAL_FPE: () => sr,
              SIGNAL_HUP: () => qe,
              SIGNAL_ILL: () => tr,
              SIGNAL_INT: () => Je,
              SIGNAL_KILL: () => ir,
              SIGNAL_NONE: () => Ze,
              SIGNAL_PIPE: () => Rr,
              SIGNAL_POLL: () => yr,
              SIGNAL_PROF: () => Ir,
              SIGNAL_PWR: () => Dr,
              SIGNAL_QUIT: () => $e,
              SIGNAL_SEGV: () => or,
              SIGNAL_STOP: () => dr,
              SIGNAL_SYS: () => Cr,
              SIGNAL_TERM: () => ar,
              SIGNAL_TRAP: () => er,
              SIGNAL_TSTP: () => Nr,
              SIGNAL_TTIN: () => Or,
              SIGNAL_TTOU: () => cr,
              SIGNAL_URG: () => Sr,
              SIGNAL_USR1: () => _r,
              SIGNAL_USR2: () => fr,
              SIGNAL_VTALRM: () => pr,
              SIGNAL_WINCH: () => Ar,
              SIGNAL_XCPU: () => hr,
              SIGNAL_XFSZ: () => Tr,
              SUBCLOCKFLAGS_SUBSCRIPTION_CLOCK_ABSTIME: () => ze,
              Subscription: () => Xe,
              WHENCE_CUR: () => ae,
              WHENCE_END: () => Ee,
              WHENCE_SET: () => le,
            }));
          const n = 0,
            s = 1,
            i = 2,
            _ = 0,
            o = 1,
            f = 2,
            R = 3,
            l = 0,
            a = 1,
            E = 2,
            u = 3,
            d = 4,
            N = 5,
            O = 6,
            c = 7,
            S = 8,
            h = 9,
            T = 10,
            p = 11,
            I = 12,
            A = 13,
            y = 14,
            D = 15,
            C = 16,
            g = 17,
            L = 18,
            U = 19,
            w = 20,
            F = 21,
            b = 22,
            m = 23,
            P = 24,
            G = 25,
            B = 26,
            x = 27,
            H = 28,
            Y = 29,
            M = 30,
            k = 31,
            V = 32,
            v = 33,
            W = 34,
            K = 35,
            j = 36,
            z = 37,
            X = 38,
            Q = 39,
            Z = 40,
            q = 41,
            J = 42,
            $ = 43,
            tt = 44,
            et = 45,
            rt = 46,
            nt = 47,
            st = 48,
            it = 49,
            _t = 50,
            ot = 51,
            ft = 52,
            Rt = 53,
            lt = 54,
            at = 55,
            Et = 56,
            ut = 57,
            dt = 58,
            Nt = 59,
            Ot = 60,
            ct = 61,
            St = 62,
            ht = 63,
            Tt = 64,
            pt = 65,
            It = 66,
            At = 67,
            yt = 68,
            Dt = 69,
            Ct = 70,
            gt = 71,
            Lt = 72,
            Ut = 73,
            wt = 74,
            Ft = 75,
            bt = 76,
            mt = 1,
            Pt = 2,
            Gt = 4,
            Bt = 8,
            xt = 16,
            Ht = 32,
            Yt = 64,
            Mt = 128,
            kt = 256,
            Vt = 512,
            vt = 1024,
            Wt = 2048,
            Kt = 4096,
            jt = 8192,
            zt = 16384,
            Xt = 32768,
            Qt = 65536,
            Zt = 1 << 17,
            qt = 1 << 18,
            Jt = 1 << 19,
            $t = 1 << 20,
            te = 1 << 21,
            ee = 1 << 22,
            re = 1 << 23,
            ne = 1 << 24,
            se = 1 << 25,
            ie = 1 << 26,
            _e = 1 << 27,
            oe = 1 << 28;
          class fe {
            static read_bytes(t, e) {
              const r = new fe();
              return (
                (r.buf = t.getUint32(e, !0)),
                (r.buf_len = t.getUint32(e + 4, !0)),
                r
              );
            }
            static read_bytes_array(t, e, r) {
              const n = [];
              for (let s = 0; s < r; s++) n.push(fe.read_bytes(t, e + 8 * s));
              return n;
            }
          }
          class Re {
            static read_bytes(t, e) {
              const r = new Re();
              return (
                (r.buf = t.getUint32(e, !0)),
                (r.buf_len = t.getUint32(e + 4, !0)),
                r
              );
            }
            static read_bytes_array(t, e, r) {
              const n = [];
              for (let s = 0; s < r; s++) n.push(Re.read_bytes(t, e + 8 * s));
              return n;
            }
          }
          const le = 0,
            ae = 1,
            Ee = 2,
            ue = 0,
            de = 1,
            Ne = 2,
            Oe = 3,
            ce = 4,
            Se = 5,
            he = 6,
            Te = 7;
          class pe {
            head_length() {
              return 24;
            }
            name_length() {
              return this.dir_name.byteLength;
            }
            write_head_bytes(t, e) {
              (t.setBigUint64(e, this.d_next, !0),
                t.setBigUint64(e + 8, this.d_ino, !0),
                t.setUint32(e + 16, this.dir_name.length, !0),
                t.setUint8(e + 20, this.d_type));
            }
            write_name_bytes(t, e, r) {
              t.set(
                this.dir_name.slice(0, Math.min(this.dir_name.byteLength, r)),
                e,
              );
            }
            constructor(t, e, r, n) {
              const s = new TextEncoder().encode(r);
              ((this.d_next = t),
                (this.d_ino = e),
                (this.d_namlen = s.byteLength),
                (this.d_type = n),
                (this.dir_name = s));
            }
          }
          const Ie = 0,
            Ae = 1,
            ye = 2,
            De = 3,
            Ce = 4,
            ge = 5,
            Le = 1,
            Ue = 2,
            we = 4,
            Fe = 8,
            be = 16;
          class me {
            write_bytes(t, e) {
              (t.setUint8(e, this.fs_filetype),
                t.setUint16(e + 2, this.fs_flags, !0),
                t.setBigUint64(e + 8, this.fs_rights_base, !0),
                t.setBigUint64(e + 16, this.fs_rights_inherited, !0));
            }
            constructor(t, e) {
              ((this.fs_rights_base = 0n),
                (this.fs_rights_inherited = 0n),
                (this.fs_filetype = t),
                (this.fs_flags = e));
            }
          }
          const Pe = 1,
            Ge = 2,
            Be = 4,
            xe = 8,
            He = 1,
            Ye = 2,
            Me = 4,
            ke = 8;
          class Ve {
            write_bytes(t, e) {
              (t.setBigUint64(e, this.dev, !0),
                t.setBigUint64(e + 8, this.ino, !0),
                t.setUint8(e + 16, this.filetype),
                t.setBigUint64(e + 24, this.nlink, !0),
                t.setBigUint64(e + 32, this.size, !0),
                t.setBigUint64(e + 38, this.atim, !0),
                t.setBigUint64(e + 46, this.mtim, !0),
                t.setBigUint64(e + 52, this.ctim, !0));
            }
            constructor(t, e, r) {
              ((this.dev = 0n),
                (this.nlink = 0n),
                (this.atim = 0n),
                (this.mtim = 0n),
                (this.ctim = 0n),
                (this.ino = t),
                (this.filetype = e),
                (this.size = r));
            }
          }
          const ve = 0,
            We = 1,
            Ke = 2,
            je = 1,
            ze = 1;
          class Xe {
            static read_bytes(t, e) {
              return new Xe(
                t.getBigUint64(e, !0),
                t.getUint8(e + 8),
                t.getUint32(e + 16, !0),
                t.getBigUint64(e + 24, !0),
                t.getUint16(e + 36, !0),
              );
            }
            constructor(t, e, r, n, s) {
              ((this.userdata = t),
                (this.eventtype = e),
                (this.clockid = r),
                (this.timeout = n),
                (this.flags = s));
            }
          }
          class Qe {
            write_bytes(t, e) {
              (t.setBigUint64(e, this.userdata, !0),
                t.setUint16(e + 8, this.error, !0),
                t.setUint8(e + 10, this.eventtype));
            }
            constructor(t, e, r) {
              ((this.userdata = t), (this.error = e), (this.eventtype = r));
            }
          }
          const Ze = 0,
            qe = 1,
            Je = 2,
            $e = 3,
            tr = 4,
            er = 5,
            rr = 6,
            nr = 7,
            sr = 8,
            ir = 9,
            _r = 10,
            or = 11,
            fr = 12,
            Rr = 13,
            lr = 14,
            ar = 15,
            Er = 16,
            ur = 17,
            dr = 18,
            Nr = 19,
            Or = 20,
            cr = 21,
            Sr = 22,
            hr = 23,
            Tr = 24,
            pr = 25,
            Ir = 26,
            Ar = 27,
            yr = 28,
            Dr = 29,
            Cr = 30,
            gr = 1,
            Lr = 2,
            Ur = 1,
            wr = 1,
            Fr = 2,
            br = 0;
          class mr {
            write_bytes(t, e) {
              t.setUint32(e, this.pr_name.byteLength, !0);
            }
            constructor(t) {
              this.pr_name = new TextEncoder().encode(t);
            }
          }
          class Pr {
            static dir(t) {
              const e = new Pr();
              return ((e.tag = br), (e.inner = new mr(t)), e);
            }
            write_bytes(t, e) {
              (t.setUint32(e, this.tag, !0), this.inner.write_bytes(t, e + 4));
            }
          }
        },
      },
      e = {};
    function r(n) {
      const s = e[n];
      if (void 0 !== s) return s.exports;
      const i = (e[n] = {exports: {}});
      return (t[n](i, i.exports, r), i.exports);
    }
    ((r.d = (t, e) => {
      for (const n in e)
        r.o(e, n) &&
          !r.o(t, n) &&
          Object.defineProperty(t, n, {enumerable: !0, get: e[n]});
    }),
      (r.o = (t, e) => Object.prototype.hasOwnProperty.call(t, e)),
      (r.r = t => {
        ('undefined' !== typeof Symbol &&
          Symbol.toStringTag &&
          Object.defineProperty(t, Symbol.toStringTag, {value: 'Module'}),
          Object.defineProperty(t, '__esModule', {value: !0}));
      }));
    const n = {};
    (r.r(n),
      r.d(n, {
        ConsoleStdout: () => O,
        Directory: () => N,
        Fd: () => f,
        File: () => u,
        Inode: () => R,
        OpenDirectory: () => a,
        OpenFile: () => l,
        OpenSyncOPFSFile: () => S,
        PreopenDirectory: () => E,
        SyncOPFSFile: () => c,
        WASI: () => o,
        WASIProcExit: () => _,
        strace: () => h,
        wasi: () => s,
      }));
    var s = r(228);
    const i = new (class {
      enable(t) {
        this.log = (function (t, e) {
          return t
            ? console.log.bind(console, '%c%s', 'color: #265BA0', e)
            : () => {};
        })(void 0 === t || t, this.prefix);
      }
      get enabled() {
        return this.isEnabled;
      }
      constructor(t) {
        ((this.isEnabled = t), (this.prefix = 'wasi:'), this.enable(t));
      }
    })(!1);
    class _ extends Error {
      constructor(t) {
        (super('exit with exit code ' + t), (this.code = t));
      }
    }
    const o = class {
      start(t) {
        this.inst = t;
        try {
          return (t.exports._start(), 0);
        } catch (t) {
          if (t instanceof _) return t.code;
          throw t;
        }
      }
      initialize(t) {
        ((this.inst = t), t.exports._initialize && t.exports._initialize());
      }
      constructor(t, e, r, n = {}) {
        ((this.args = []),
          (this.env = []),
          (this.fds = []),
          i.enable(n.debug),
          (this.args = t),
          (this.env = e),
          (this.fds = r));
        const o = this;
        this.wasiImport = {
          args_sizes_get(t, e) {
            const r = new DataView(o.inst.exports.memory.buffer);
            r.setUint32(t, o.args.length, !0);
            let n = 0;
            for (const t of o.args) n += t.length + 1;
            return (
              r.setUint32(e, n, !0),
              i.log(r.getUint32(t, !0), r.getUint32(e, !0)),
              0
            );
          },
          args_get(t, e) {
            const r = new DataView(o.inst.exports.memory.buffer),
              n = new Uint8Array(o.inst.exports.memory.buffer),
              s = e;
            for (let s = 0; s < o.args.length; s++) {
              (r.setUint32(t, e, !0), (t += 4));
              const i = new TextEncoder().encode(o.args[s]);
              (n.set(i, e), r.setUint8(e + i.length, 0), (e += i.length + 1));
            }
            return (
              i.enabled &&
                i.log(new TextDecoder('utf-8').decode(n.slice(s, e))),
              0
            );
          },
          environ_sizes_get(t, e) {
            const r = new DataView(o.inst.exports.memory.buffer);
            r.setUint32(t, o.env.length, !0);
            let n = 0;
            for (const t of o.env) n += new TextEncoder().encode(t).length + 1;
            return (
              r.setUint32(e, n, !0),
              i.log(r.getUint32(t, !0), r.getUint32(e, !0)),
              0
            );
          },
          environ_get(t, e) {
            const r = new DataView(o.inst.exports.memory.buffer),
              n = new Uint8Array(o.inst.exports.memory.buffer),
              s = e;
            for (let s = 0; s < o.env.length; s++) {
              (r.setUint32(t, e, !0), (t += 4));
              const i = new TextEncoder().encode(o.env[s]);
              (n.set(i, e), r.setUint8(e + i.length, 0), (e += i.length + 1));
            }
            return (
              i.enabled &&
                i.log(new TextDecoder('utf-8').decode(n.slice(s, e))),
              0
            );
          },
          clock_res_get(t, e) {
            let r;
            switch (t) {
              case s.CLOCKID_MONOTONIC:
                r = 5000n;
                break;
              case s.CLOCKID_REALTIME:
                r = 1000000n;
                break;
              default:
                return s.ERRNO_NOSYS;
            }
            return (
              new DataView(o.inst.exports.memory.buffer).setBigUint64(e, r, !0),
              s.ERRNO_SUCCESS
            );
          },
          clock_time_get(t, e, r) {
            const n = new DataView(o.inst.exports.memory.buffer);
            if (t === s.CLOCKID_REALTIME)
              n.setBigUint64(r, 1000000n * BigInt(new Date().getTime()), !0);
            else if (t == s.CLOCKID_MONOTONIC) {
              let t;
              try {
                t = BigInt(Math.round(1e6 * performance.now()));
              } catch (e) {
                t = 0n;
              }
              n.setBigUint64(r, t, !0);
            } else n.setBigUint64(r, 0n, !0);
            return 0;
          },
          fd_advise: (t, e, r, n) =>
            null != o.fds[t] ? s.ERRNO_SUCCESS : s.ERRNO_BADF,
          fd_allocate: (t, e, r) =>
            null != o.fds[t] ? o.fds[t].fd_allocate(e, r) : s.ERRNO_BADF,
          fd_close(t) {
            if (null != o.fds[t]) {
              const e = o.fds[t].fd_close();
              return ((o.fds[t] = void 0), e);
            }
            return s.ERRNO_BADF;
          },
          fd_datasync: t =>
            null != o.fds[t] ? o.fds[t].fd_sync() : s.ERRNO_BADF,
          fd_fdstat_get(t, e) {
            if (null != o.fds[t]) {
              const {ret: r, fdstat: n} = o.fds[t].fd_fdstat_get();
              return (
                null != n &&
                  n.write_bytes(new DataView(o.inst.exports.memory.buffer), e),
                r
              );
            }
            return s.ERRNO_BADF;
          },
          fd_fdstat_set_flags: (t, e) =>
            null != o.fds[t] ? o.fds[t].fd_fdstat_set_flags(e) : s.ERRNO_BADF,
          fd_fdstat_set_rights: (t, e, r) =>
            null != o.fds[t]
              ? o.fds[t].fd_fdstat_set_rights(e, r)
              : s.ERRNO_BADF,
          fd_filestat_get(t, e) {
            if (null != o.fds[t]) {
              const {ret: r, filestat: n} = o.fds[t].fd_filestat_get();
              return (
                null != n &&
                  n.write_bytes(new DataView(o.inst.exports.memory.buffer), e),
                r
              );
            }
            return s.ERRNO_BADF;
          },
          fd_filestat_set_size: (t, e) =>
            null != o.fds[t] ? o.fds[t].fd_filestat_set_size(e) : s.ERRNO_BADF,
          fd_filestat_set_times: (t, e, r, n) =>
            null != o.fds[t]
              ? o.fds[t].fd_filestat_set_times(e, r, n)
              : s.ERRNO_BADF,
          fd_pread(t, e, r, n, i) {
            const _ = new DataView(o.inst.exports.memory.buffer),
              f = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const R = s.Iovec.read_bytes_array(_, e, r);
              let l = 0;
              for (const e of R) {
                const {ret: r, data: R} = o.fds[t].fd_pread(e.buf_len, n);
                if (r != s.ERRNO_SUCCESS) return (_.setUint32(i, l, !0), r);
                if (
                  (f.set(R, e.buf),
                  (l += R.length),
                  (n += BigInt(R.length)),
                  R.length != e.buf_len)
                )
                  break;
              }
              return (_.setUint32(i, l, !0), s.ERRNO_SUCCESS);
            }
            return s.ERRNO_BADF;
          },
          fd_prestat_get(t, e) {
            const r = new DataView(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const {ret: n, prestat: s} = o.fds[t].fd_prestat_get();
              return (null != s && s.write_bytes(r, e), n);
            }
            return s.ERRNO_BADF;
          },
          fd_prestat_dir_name(t, e, r) {
            if (null != o.fds[t]) {
              const {ret: n, prestat: i} = o.fds[t].fd_prestat_get();
              if (null == i) return n;
              const _ = i.inner.pr_name;
              return (
                new Uint8Array(o.inst.exports.memory.buffer).set(
                  _.slice(0, r),
                  e,
                ),
                _.byteLength > r ? s.ERRNO_NAMETOOLONG : s.ERRNO_SUCCESS
              );
            }
            return s.ERRNO_BADF;
          },
          fd_pwrite(t, e, r, n, i) {
            const _ = new DataView(o.inst.exports.memory.buffer),
              f = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const R = s.Ciovec.read_bytes_array(_, e, r);
              let l = 0;
              for (const e of R) {
                const r = f.slice(e.buf, e.buf + e.buf_len),
                  {ret: R, nwritten: a} = o.fds[t].fd_pwrite(r, n);
                if (R != s.ERRNO_SUCCESS) return (_.setUint32(i, l, !0), R);
                if (((l += a), (n += BigInt(a)), a != r.byteLength)) break;
              }
              return (_.setUint32(i, l, !0), s.ERRNO_SUCCESS);
            }
            return s.ERRNO_BADF;
          },
          fd_read(t, e, r, n) {
            const i = new DataView(o.inst.exports.memory.buffer),
              _ = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const f = s.Iovec.read_bytes_array(i, e, r);
              let R = 0;
              for (const e of f) {
                const {ret: r, data: f} = o.fds[t].fd_read(e.buf_len);
                if (r != s.ERRNO_SUCCESS) return (i.setUint32(n, R, !0), r);
                if ((_.set(f, e.buf), (R += f.length), f.length != e.buf_len))
                  break;
              }
              return (i.setUint32(n, R, !0), s.ERRNO_SUCCESS);
            }
            return s.ERRNO_BADF;
          },
          fd_readdir(t, e, r, n, i) {
            const _ = new DataView(o.inst.exports.memory.buffer),
              f = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              let s = 0;
              for (;;) {
                const {ret: R, dirent: l} = o.fds[t].fd_readdir_single(n);
                if (0 != R) return (_.setUint32(i, s, !0), R);
                if (null == l) break;
                if (r - s < l.head_length()) {
                  s = r;
                  break;
                }
                const a = new ArrayBuffer(l.head_length());
                if (
                  (l.write_head_bytes(new DataView(a), 0),
                  f.set(
                    new Uint8Array(a).slice(0, Math.min(a.byteLength, r - s)),
                    e,
                  ),
                  (e += l.head_length()),
                  (s += l.head_length()),
                  r - s < l.name_length())
                ) {
                  s = r;
                  break;
                }
                (l.write_name_bytes(f, e, r - s),
                  (e += l.name_length()),
                  (s += l.name_length()),
                  (n = l.d_next));
              }
              return (_.setUint32(i, s, !0), 0);
            }
            return s.ERRNO_BADF;
          },
          fd_renumber(t, e) {
            if (null != o.fds[t] && null != o.fds[e]) {
              const r = o.fds[e].fd_close();
              return 0 != r
                ? r
                : ((o.fds[e] = o.fds[t]), (o.fds[t] = void 0), 0);
            }
            return s.ERRNO_BADF;
          },
          fd_seek(t, e, r, n) {
            const i = new DataView(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const {ret: s, offset: _} = o.fds[t].fd_seek(e, r);
              return (i.setBigInt64(n, _, !0), s);
            }
            return s.ERRNO_BADF;
          },
          fd_sync: t => (null != o.fds[t] ? o.fds[t].fd_sync() : s.ERRNO_BADF),
          fd_tell(t, e) {
            const r = new DataView(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const {ret: n, offset: s} = o.fds[t].fd_tell();
              return (r.setBigUint64(e, s, !0), n);
            }
            return s.ERRNO_BADF;
          },
          fd_write(t, e, r, n) {
            const i = new DataView(o.inst.exports.memory.buffer),
              _ = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const f = s.Ciovec.read_bytes_array(i, e, r);
              let R = 0;
              for (const e of f) {
                const r = _.slice(e.buf, e.buf + e.buf_len),
                  {ret: f, nwritten: l} = o.fds[t].fd_write(r);
                if (f != s.ERRNO_SUCCESS) return (i.setUint32(n, R, !0), f);
                if (((R += l), l != r.byteLength)) break;
              }
              return (i.setUint32(n, R, !0), s.ERRNO_SUCCESS);
            }
            return s.ERRNO_BADF;
          },
          path_create_directory(t, e, r) {
            const n = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const s = new TextDecoder('utf-8').decode(n.slice(e, e + r));
              return o.fds[t].path_create_directory(s);
            }
            return s.ERRNO_BADF;
          },
          path_filestat_get(t, e, r, n, i) {
            const _ = new DataView(o.inst.exports.memory.buffer),
              f = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const s = new TextDecoder('utf-8').decode(f.slice(r, r + n)),
                {ret: R, filestat: l} = o.fds[t].path_filestat_get(e, s);
              return (null != l && l.write_bytes(_, i), R);
            }
            return s.ERRNO_BADF;
          },
          path_filestat_set_times(t, e, r, n, i, _, f) {
            const R = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const s = new TextDecoder('utf-8').decode(R.slice(r, r + n));
              return o.fds[t].path_filestat_set_times(e, s, i, _, f);
            }
            return s.ERRNO_BADF;
          },
          path_link(t, e, r, n, i, _, f) {
            const R = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t] && null != o.fds[i]) {
              const s = new TextDecoder('utf-8').decode(R.slice(r, r + n)),
                l = new TextDecoder('utf-8').decode(R.slice(_, _ + f)),
                {ret: a, inode_obj: E} = o.fds[t].path_lookup(s, e);
              return null == E ? a : o.fds[i].path_link(l, E, !1);
            }
            return s.ERRNO_BADF;
          },
          path_open(t, e, r, n, _, f, R, l, a) {
            const E = new DataView(o.inst.exports.memory.buffer),
              u = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const s = new TextDecoder('utf-8').decode(u.slice(r, r + n));
              i.log(s);
              const {ret: d, fd_obj: N} = o.fds[t].path_open(e, s, _, f, R, l);
              if (0 != d) return d;
              o.fds.push(N);
              const O = o.fds.length - 1;
              return (E.setUint32(a, O, !0), 0);
            }
            return s.ERRNO_BADF;
          },
          path_readlink(t, e, r, n, _, f) {
            const R = new DataView(o.inst.exports.memory.buffer),
              l = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const a = new TextDecoder('utf-8').decode(l.slice(e, e + r));
              i.log(a);
              const {ret: E, data: u} = o.fds[t].path_readlink(a);
              if (null != u) {
                const t = new TextEncoder().encode(u);
                if (t.length > _) return (R.setUint32(f, 0, !0), s.ERRNO_BADF);
                (l.set(t, n), R.setUint32(f, t.length, !0));
              }
              return E;
            }
            return s.ERRNO_BADF;
          },
          path_remove_directory(t, e, r) {
            const n = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const s = new TextDecoder('utf-8').decode(n.slice(e, e + r));
              return o.fds[t].path_remove_directory(s);
            }
            return s.ERRNO_BADF;
          },
          path_rename(t, e, r, n, i, _) {
            const f = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t] && null != o.fds[n]) {
              const R = new TextDecoder('utf-8').decode(f.slice(e, e + r)),
                l = new TextDecoder('utf-8').decode(f.slice(i, i + _));
              let {ret: a, inode_obj: E} = o.fds[t].path_unlink(R);
              if (null == E) return a;
              if (
                ((a = o.fds[n].path_link(l, E, !0)),
                a != s.ERRNO_SUCCESS &&
                  o.fds[t].path_link(R, E, !0) != s.ERRNO_SUCCESS)
              )
                throw 'path_link should always return success when relinking an inode back to the original place';
              return a;
            }
            return s.ERRNO_BADF;
          },
          path_symlink(t, e, r, n, i) {
            const _ = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[r]) {
              const f = new TextDecoder('utf-8').decode(_.slice(t, t + e)),
                R = new TextDecoder('utf-8').decode(_.slice(n, n + i));
              return o.fds[r].path_symlink(f, R);
            }
            return s.ERRNO_BADF;
          },
          path_unlink_file(t, e, r) {
            const n = new Uint8Array(o.inst.exports.memory.buffer);
            if (null != o.fds[t]) {
              const s = new TextDecoder('utf-8').decode(n.slice(e, e + r));
              return o.fds[t].path_unlink_file(s);
            }
            return s.ERRNO_BADF;
          },
          poll_oneoff(t, e, r) {
            if (0 === r) return s.ERRNO_INVAL;
            if (r > 1)
              return (
                i.log('poll_oneoff: only a single subscription is supported'),
                s.ERRNO_NOTSUP
              );
            const n = new DataView(o.inst.exports.memory.buffer),
              _ = s.Subscription.read_bytes(n, t),
              f = _.eventtype,
              R = _.clockid,
              l = _.timeout;
            if (f !== s.EVENTTYPE_CLOCK)
              return (
                i.log('poll_oneoff: only clock subscriptions are supported'),
                s.ERRNO_NOTSUP
              );
            let a;
            if (R === s.CLOCKID_MONOTONIC)
              a = () => BigInt(Math.round(1e6 * performance.now()));
            else {
              if (R !== s.CLOCKID_REALTIME) return s.ERRNO_INVAL;
              a = () => 1000000n * BigInt(new Date().getTime());
            }
            const E =
              0 !== (_.flags & s.SUBCLOCKFLAGS_SUBSCRIPTION_CLOCK_ABSTIME)
                ? l
                : a() + l;
            for (; E > a(); );
            return (
              new s.Event(_.userdata, s.ERRNO_SUCCESS, f).write_bytes(n, e),
              s.ERRNO_SUCCESS
            );
          },
          proc_exit(t) {
            throw new _(t);
          },
          proc_raise(t) {
            throw 'raised signal ' + t;
          },
          sched_yield() {},
          random_get(t, e) {
            const r = new Uint8Array(o.inst.exports.memory.buffer).subarray(
              t,
              t + e,
            );
            if (
              !('crypto' in globalThis) ||
              ('undefined' !== typeof SharedArrayBuffer &&
                o.inst.exports.memory.buffer instanceof SharedArrayBuffer)
            )
              for (let t = 0; t < e; t++) r[t] = (256 * Math.random()) | 0;
            else
              for (let t = 0; t < e; t += 65536)
                crypto.getRandomValues(r.subarray(t, t + 65536));
          },
          sock_recv(t, e, r) {
            throw 'sockets not supported';
          },
          sock_send(t, e, r) {
            throw 'sockets not supported';
          },
          sock_shutdown(t, e) {
            throw 'sockets not supported';
          },
          sock_accept(t, e) {
            throw 'sockets not supported';
          },
        };
      }
    };
    class f {
      fd_allocate(t, e) {
        return s.ERRNO_NOTSUP;
      }
      fd_close() {
        return 0;
      }
      fd_fdstat_get() {
        return {ret: s.ERRNO_NOTSUP, fdstat: null};
      }
      fd_fdstat_set_flags(t) {
        return s.ERRNO_NOTSUP;
      }
      fd_fdstat_set_rights(t, e) {
        return s.ERRNO_NOTSUP;
      }
      fd_filestat_get() {
        return {ret: s.ERRNO_NOTSUP, filestat: null};
      }
      fd_filestat_set_size(t) {
        return s.ERRNO_NOTSUP;
      }
      fd_filestat_set_times(t, e, r) {
        return s.ERRNO_NOTSUP;
      }
      fd_pread(t, e) {
        return {ret: s.ERRNO_NOTSUP, data: new Uint8Array()};
      }
      fd_prestat_get() {
        return {ret: s.ERRNO_NOTSUP, prestat: null};
      }
      fd_pwrite(t, e) {
        return {ret: s.ERRNO_NOTSUP, nwritten: 0};
      }
      fd_read(t) {
        return {ret: s.ERRNO_NOTSUP, data: new Uint8Array()};
      }
      fd_readdir_single(t) {
        return {ret: s.ERRNO_NOTSUP, dirent: null};
      }
      fd_seek(t, e) {
        return {ret: s.ERRNO_NOTSUP, offset: 0n};
      }
      fd_sync() {
        return 0;
      }
      fd_tell() {
        return {ret: s.ERRNO_NOTSUP, offset: 0n};
      }
      fd_write(t) {
        return {ret: s.ERRNO_NOTSUP, nwritten: 0};
      }
      path_create_directory(t) {
        return s.ERRNO_NOTSUP;
      }
      path_filestat_get(t, e) {
        return {ret: s.ERRNO_NOTSUP, filestat: null};
      }
      path_filestat_set_times(t, e, r, n, i) {
        return s.ERRNO_NOTSUP;
      }
      path_link(t, e, r) {
        return s.ERRNO_NOTSUP;
      }
      path_unlink(t) {
        return {ret: s.ERRNO_NOTSUP, inode_obj: null};
      }
      path_lookup(t, e) {
        return {ret: s.ERRNO_NOTSUP, inode_obj: null};
      }
      path_open(t, e, r, n, i, _) {
        return {ret: s.ERRNO_NOTDIR, fd_obj: null};
      }
      path_readlink(t) {
        return {ret: s.ERRNO_NOTSUP, data: null};
      }
      path_remove_directory(t) {
        return s.ERRNO_NOTSUP;
      }
      path_rename(t, e, r) {
        return s.ERRNO_NOTSUP;
      }
      path_unlink_file(t) {
        return s.ERRNO_NOTSUP;
      }
    }
    class R {
      static issue_ino() {
        return R.next_ino++;
      }
      static root_ino() {
        return 0n;
      }
      constructor() {
        this.ino = R.issue_ino();
      }
    }
    R.next_ino = 1n;
    class l extends f {
      fd_allocate(t, e) {
        if (this.file.size > t + e);
        else {
          const r = new Uint8Array(Number(t + e));
          (r.set(this.file.data, 0), (this.file.data = r));
        }
        return s.ERRNO_SUCCESS;
      }
      fd_fdstat_get() {
        return {ret: 0, fdstat: new s.Fdstat(s.FILETYPE_REGULAR_FILE, 0)};
      }
      fd_filestat_set_size(t) {
        if (this.file.size > t)
          this.file.data = new Uint8Array(
            this.file.data.buffer.slice(0, Number(t)),
          );
        else {
          const e = new Uint8Array(Number(t));
          (e.set(this.file.data, 0), (this.file.data = e));
        }
        return s.ERRNO_SUCCESS;
      }
      fd_read(t) {
        const e = this.file.data.slice(
          Number(this.file_pos),
          Number(this.file_pos + BigInt(t)),
        );
        return ((this.file_pos += BigInt(e.length)), {ret: 0, data: e});
      }
      fd_pread(t, e) {
        return {
          ret: 0,
          data: this.file.data.slice(Number(e), Number(e + BigInt(t))),
        };
      }
      fd_seek(t, e) {
        let r;
        switch (e) {
          case s.WHENCE_SET:
            r = t;
            break;
          case s.WHENCE_CUR:
            r = this.file_pos + t;
            break;
          case s.WHENCE_END:
            r = BigInt(this.file.data.byteLength) + t;
            break;
          default:
            return {ret: s.ERRNO_INVAL, offset: 0n};
        }
        return r < 0
          ? {ret: s.ERRNO_INVAL, offset: 0n}
          : ((this.file_pos = r), {ret: 0, offset: this.file_pos});
      }
      fd_tell() {
        return {ret: 0, offset: this.file_pos};
      }
      fd_write(t) {
        if (this.file.readonly) return {ret: s.ERRNO_BADF, nwritten: 0};
        if (this.file_pos + BigInt(t.byteLength) > this.file.size) {
          const e = this.file.data;
          ((this.file.data = new Uint8Array(
            Number(this.file_pos + BigInt(t.byteLength)),
          )),
            this.file.data.set(e));
        }
        return (
          this.file.data.set(t, Number(this.file_pos)),
          (this.file_pos += BigInt(t.byteLength)),
          {ret: 0, nwritten: t.byteLength}
        );
      }
      fd_pwrite(t, e) {
        if (this.file.readonly) return {ret: s.ERRNO_BADF, nwritten: 0};
        if (e + BigInt(t.byteLength) > this.file.size) {
          const r = this.file.data;
          ((this.file.data = new Uint8Array(Number(e + BigInt(t.byteLength)))),
            this.file.data.set(r));
        }
        return (
          this.file.data.set(t, Number(e)),
          {ret: 0, nwritten: t.byteLength}
        );
      }
      fd_filestat_get() {
        return {ret: 0, filestat: this.file.stat()};
      }
      constructor(t) {
        (super(), (this.file_pos = 0n), (this.file = t));
      }
    }
    class a extends f {
      fd_seek(t, e) {
        return {ret: s.ERRNO_BADF, offset: 0n};
      }
      fd_tell() {
        return {ret: s.ERRNO_BADF, offset: 0n};
      }
      fd_allocate(t, e) {
        return s.ERRNO_BADF;
      }
      fd_fdstat_get() {
        return {ret: 0, fdstat: new s.Fdstat(s.FILETYPE_DIRECTORY, 0)};
      }
      fd_readdir_single(t) {
        if (
          (i.enabled &&
            (i.log('readdir_single', t), i.log(t, this.dir.contents.keys())),
          0n == t)
        )
          return {
            ret: s.ERRNO_SUCCESS,
            dirent: new s.Dirent(1n, this.dir.ino, '.', s.FILETYPE_DIRECTORY),
          };
        if (1n == t)
          return {
            ret: s.ERRNO_SUCCESS,
            dirent: new s.Dirent(
              2n,
              this.dir.parent_ino(),
              '..',
              s.FILETYPE_DIRECTORY,
            ),
          };
        if (t >= BigInt(this.dir.contents.size) + 2n)
          return {ret: 0, dirent: null};
        const [e, r] = Array.from(this.dir.contents.entries())[Number(t - 2n)];
        return {
          ret: 0,
          dirent: new s.Dirent(t + 1n, r.ino, e, r.stat().filetype),
        };
      }
      path_filestat_get(t, e) {
        const {ret: r, path: n} = d.from(e);
        if (null == n) return {ret: r, filestat: null};
        const {ret: s, entry: i} = this.dir.get_entry_for_path(n);
        return null == i
          ? {ret: s, filestat: null}
          : {ret: 0, filestat: i.stat()};
      }
      path_lookup(t, e) {
        const {ret: r, path: n} = d.from(t);
        if (null == n) return {ret: r, inode_obj: null};
        const {ret: i, entry: _} = this.dir.get_entry_for_path(n);
        return null == _
          ? {ret: i, inode_obj: null}
          : {ret: s.ERRNO_SUCCESS, inode_obj: _};
      }
      path_open(t, e, r, n, i, _) {
        const {ret: o, path: f} = d.from(e);
        if (null == f) return {ret: o, fd_obj: null};
        let {ret: R, entry: l} = this.dir.get_entry_for_path(f);
        if (null == l) {
          if (R != s.ERRNO_NOENT) return {ret: R, fd_obj: null};
          if ((r & s.OFLAGS_CREAT) != s.OFLAGS_CREAT)
            return {ret: s.ERRNO_NOENT, fd_obj: null};
          {
            const {ret: t, entry: n} = this.dir.create_entry_for_path(
              e,
              (r & s.OFLAGS_DIRECTORY) == s.OFLAGS_DIRECTORY,
            );
            if (null == n) return {ret: t, fd_obj: null};
            l = n;
          }
        } else if ((r & s.OFLAGS_EXCL) == s.OFLAGS_EXCL)
          return {ret: s.ERRNO_EXIST, fd_obj: null};
        return (r & s.OFLAGS_DIRECTORY) == s.OFLAGS_DIRECTORY &&
          l.stat().filetype !== s.FILETYPE_DIRECTORY
          ? {ret: s.ERRNO_NOTDIR, fd_obj: null}
          : l.path_open(r, n, _);
      }
      path_create_directory(t) {
        return this.path_open(
          0,
          t,
          s.OFLAGS_CREAT | s.OFLAGS_DIRECTORY,
          0n,
          0n,
          0,
        ).ret;
      }
      path_link(t, e, r) {
        const {ret: n, path: i} = d.from(t);
        if (null == i) return n;
        if (i.is_dir) return s.ERRNO_NOENT;
        const {
          ret: _,
          parent_entry: o,
          filename: f,
          entry: R,
        } = this.dir.get_parent_dir_and_entry_for_path(i, !0);
        if (null == o || null == f) return _;
        if (null != R) {
          const t = e.stat().filetype == s.FILETYPE_DIRECTORY,
            n = R.stat().filetype == s.FILETYPE_DIRECTORY;
          if (t && n) {
            if (!(r && R instanceof N)) return s.ERRNO_EXIST;
            if (0 != R.contents.size) return s.ERRNO_NOTEMPTY;
          } else {
            if (t && !n) return s.ERRNO_NOTDIR;
            if (!t && n) return s.ERRNO_ISDIR;
            if (
              e.stat().filetype != s.FILETYPE_REGULAR_FILE ||
              R.stat().filetype != s.FILETYPE_REGULAR_FILE
            )
              return s.ERRNO_EXIST;
          }
        }
        return r || e.stat().filetype != s.FILETYPE_DIRECTORY
          ? (o.contents.set(f, e), s.ERRNO_SUCCESS)
          : s.ERRNO_PERM;
      }
      path_unlink(t) {
        const {ret: e, path: r} = d.from(t);
        if (null == r) return {ret: e, inode_obj: null};
        const {
          ret: n,
          parent_entry: i,
          filename: _,
          entry: o,
        } = this.dir.get_parent_dir_and_entry_for_path(r, !0);
        return null == i || null == _
          ? {ret: n, inode_obj: null}
          : null == o
            ? {ret: s.ERRNO_NOENT, inode_obj: null}
            : (i.contents.delete(_), {ret: s.ERRNO_SUCCESS, inode_obj: o});
      }
      path_unlink_file(t) {
        const {ret: e, path: r} = d.from(t);
        if (null == r) return e;
        const {
          ret: n,
          parent_entry: i,
          filename: _,
          entry: o,
        } = this.dir.get_parent_dir_and_entry_for_path(r, !1);
        return null == i || null == _ || null == o
          ? n
          : o.stat().filetype === s.FILETYPE_DIRECTORY
            ? s.ERRNO_ISDIR
            : (i.contents.delete(_), s.ERRNO_SUCCESS);
      }
      path_remove_directory(t) {
        const {ret: e, path: r} = d.from(t);
        if (null == r) return e;
        const {
          ret: n,
          parent_entry: i,
          filename: _,
          entry: o,
        } = this.dir.get_parent_dir_and_entry_for_path(r, !1);
        return null == i || null == _ || null == o
          ? n
          : o instanceof N && o.stat().filetype === s.FILETYPE_DIRECTORY
            ? 0 !== o.contents.size
              ? s.ERRNO_NOTEMPTY
              : i.contents.delete(_)
                ? s.ERRNO_SUCCESS
                : s.ERRNO_NOENT
            : s.ERRNO_NOTDIR;
      }
      fd_filestat_get() {
        return {ret: 0, filestat: this.dir.stat()};
      }
      fd_filestat_set_size(t) {
        return s.ERRNO_BADF;
      }
      fd_read(t) {
        return {ret: s.ERRNO_BADF, data: new Uint8Array()};
      }
      fd_pread(t, e) {
        return {ret: s.ERRNO_BADF, data: new Uint8Array()};
      }
      fd_write(t) {
        return {ret: s.ERRNO_BADF, nwritten: 0};
      }
      fd_pwrite(t, e) {
        return {ret: s.ERRNO_BADF, nwritten: 0};
      }
      constructor(t) {
        (super(), (this.dir = t));
      }
    }
    class E extends a {
      fd_prestat_get() {
        return {ret: 0, prestat: s.Prestat.dir(this.prestat_name)};
      }
      constructor(t, e) {
        (super(new N(e)), (this.prestat_name = t));
      }
    }
    class u extends R {
      path_open(t, e, r) {
        if (
          this.readonly &&
          (e & BigInt(s.RIGHTS_FD_WRITE)) == BigInt(s.RIGHTS_FD_WRITE)
        )
          return {ret: s.ERRNO_PERM, fd_obj: null};
        if ((t & s.OFLAGS_TRUNC) == s.OFLAGS_TRUNC) {
          if (this.readonly) return {ret: s.ERRNO_PERM, fd_obj: null};
          this.data = new Uint8Array([]);
        }
        const n = new l(this);
        return (
          r & s.FDFLAGS_APPEND && n.fd_seek(0n, s.WHENCE_END),
          {ret: s.ERRNO_SUCCESS, fd_obj: n}
        );
      }
      get size() {
        return BigInt(this.data.byteLength);
      }
      stat() {
        return new s.Filestat(this.ino, s.FILETYPE_REGULAR_FILE, this.size);
      }
      constructor(t, e) {
        (super(),
          (this.data = new Uint8Array(t)),
          (this.readonly = !!e?.readonly));
      }
    }
    const d = class t {
      static from(e) {
        const r = new t();
        if (((r.is_dir = e.endsWith('/')), e.startsWith('/')))
          return {ret: s.ERRNO_NOTCAPABLE, path: null};
        if (e.includes('\0')) return {ret: s.ERRNO_INVAL, path: null};
        for (const t of e.split('/'))
          if ('' !== t && '.' !== t)
            if ('..' !== t) r.parts.push(t);
            else if (null == r.parts.pop())
              return {ret: s.ERRNO_NOTCAPABLE, path: null};
        return {ret: s.ERRNO_SUCCESS, path: r};
      }
      to_path_string() {
        let t = this.parts.join('/');
        return (this.is_dir && (t += '/'), t);
      }
      constructor() {
        ((this.parts = []), (this.is_dir = !1));
      }
    };
    class N extends R {
      parent_ino() {
        return null == this.parent ? R.root_ino() : this.parent.ino;
      }
      path_open(t, e, r) {
        return {ret: s.ERRNO_SUCCESS, fd_obj: new a(this)};
      }
      stat() {
        return new s.Filestat(this.ino, s.FILETYPE_DIRECTORY, 0n);
      }
      get_entry_for_path(t) {
        let e = this;
        for (const r of t.parts) {
          if (!(e instanceof N)) return {ret: s.ERRNO_NOTDIR, entry: null};
          const t = e.contents.get(r);
          if (void 0 === t)
            return (i.log(r), {ret: s.ERRNO_NOENT, entry: null});
          e = t;
        }
        return t.is_dir && e.stat().filetype != s.FILETYPE_DIRECTORY
          ? {ret: s.ERRNO_NOTDIR, entry: null}
          : {ret: s.ERRNO_SUCCESS, entry: e};
      }
      get_parent_dir_and_entry_for_path(t, e) {
        const r = t.parts.pop();
        if (void 0 === r)
          return {
            ret: s.ERRNO_INVAL,
            parent_entry: null,
            filename: null,
            entry: null,
          };
        const {ret: n, entry: i} = this.get_entry_for_path(t);
        if (null == i)
          return {ret: n, parent_entry: null, filename: null, entry: null};
        if (!(i instanceof N))
          return {
            ret: s.ERRNO_NOTDIR,
            parent_entry: null,
            filename: null,
            entry: null,
          };
        const _ = i.contents.get(r);
        return void 0 === _
          ? e
            ? {ret: s.ERRNO_SUCCESS, parent_entry: i, filename: r, entry: null}
            : {
                ret: s.ERRNO_NOENT,
                parent_entry: null,
                filename: null,
                entry: null,
              }
          : t.is_dir && _.stat().filetype != s.FILETYPE_DIRECTORY
            ? {
                ret: s.ERRNO_NOTDIR,
                parent_entry: null,
                filename: null,
                entry: null,
              }
            : {ret: s.ERRNO_SUCCESS, parent_entry: i, filename: r, entry: _};
      }
      create_entry_for_path(t, e) {
        const {ret: r, path: n} = d.from(t);
        if (null == n) return {ret: r, entry: null};
        let _,
          {
            ret: o,
            parent_entry: f,
            filename: R,
            entry: l,
          } = this.get_parent_dir_and_entry_for_path(n, !0);
        return null == f || null == R
          ? {ret: o, entry: null}
          : null != l
            ? {ret: s.ERRNO_EXIST, entry: null}
            : (i.log('create', n),
              (_ = e ? new N(new Map()) : new u(new ArrayBuffer(0))),
              f.contents.set(R, _),
              (l = _),
              {ret: s.ERRNO_SUCCESS, entry: l});
      }
      constructor(t) {
        (super(),
          (this.parent = null),
          (this.contents = t instanceof Array ? new Map(t) : t));
        for (const t of this.contents.values())
          t instanceof N && (t.parent = this);
      }
    }
    class O extends f {
      fd_filestat_get() {
        return {
          ret: 0,
          filestat: new s.Filestat(
            this.ino,
            s.FILETYPE_CHARACTER_DEVICE,
            BigInt(0),
          ),
        };
      }
      fd_fdstat_get() {
        const t = new s.Fdstat(s.FILETYPE_CHARACTER_DEVICE, 0);
        return (
          (t.fs_rights_base = BigInt(s.RIGHTS_FD_WRITE)),
          {ret: 0, fdstat: t}
        );
      }
      fd_write(t) {
        return (this.write(t), {ret: 0, nwritten: t.byteLength});
      }
      static lineBuffered(t) {
        const e = new TextDecoder('utf-8', {fatal: !1});
        let r = '';
        return new O(n => {
          r += e.decode(n, {stream: !0});
          const s = r.split('\n');
          for (const [e, n] of s.entries()) e < s.length - 1 ? t(n) : (r = n);
        });
      }
      constructor(t) {
        (super(), (this.ino = R.issue_ino()), (this.write = t));
      }
    }
    class c extends R {
      path_open(t, e, r) {
        if (
          this.readonly &&
          (e & BigInt(s.RIGHTS_FD_WRITE)) == BigInt(s.RIGHTS_FD_WRITE)
        )
          return {ret: s.ERRNO_PERM, fd_obj: null};
        if ((t & s.OFLAGS_TRUNC) == s.OFLAGS_TRUNC) {
          if (this.readonly) return {ret: s.ERRNO_PERM, fd_obj: null};
          this.handle.truncate(0);
        }
        const n = new S(this);
        return (
          r & s.FDFLAGS_APPEND && n.fd_seek(0n, s.WHENCE_END),
          {ret: s.ERRNO_SUCCESS, fd_obj: n}
        );
      }
      get size() {
        return BigInt(this.handle.getSize());
      }
      stat() {
        return new s.Filestat(this.ino, s.FILETYPE_REGULAR_FILE, this.size);
      }
      constructor(t, e) {
        (super(), (this.handle = t), (this.readonly = !!e?.readonly));
      }
    }
    class S extends f {
      fd_allocate(t, e) {
        return (
          BigInt(this.file.handle.getSize()) > t + e ||
            this.file.handle.truncate(Number(t + e)),
          s.ERRNO_SUCCESS
        );
      }
      fd_fdstat_get() {
        return {ret: 0, fdstat: new s.Fdstat(s.FILETYPE_REGULAR_FILE, 0)};
      }
      fd_filestat_get() {
        return {
          ret: 0,
          filestat: new s.Filestat(
            this.ino,
            s.FILETYPE_REGULAR_FILE,
            BigInt(this.file.handle.getSize()),
          ),
        };
      }
      fd_filestat_set_size(t) {
        return (this.file.handle.truncate(Number(t)), s.ERRNO_SUCCESS);
      }
      fd_read(t) {
        const e = new Uint8Array(t),
          r = this.file.handle.read(e, {at: Number(this.position)});
        return ((this.position += BigInt(r)), {ret: 0, data: e.slice(0, r)});
      }
      fd_seek(t, e) {
        let r;
        switch (e) {
          case s.WHENCE_SET:
            r = BigInt(t);
            break;
          case s.WHENCE_CUR:
            r = this.position + BigInt(t);
            break;
          case s.WHENCE_END:
            r = BigInt(this.file.handle.getSize()) + BigInt(t);
            break;
          default:
            return {ret: s.ERRNO_INVAL, offset: 0n};
        }
        return r < 0
          ? {ret: s.ERRNO_INVAL, offset: 0n}
          : ((this.position = r),
            {ret: s.ERRNO_SUCCESS, offset: this.position});
      }
      fd_write(t) {
        if (this.file.readonly) return {ret: s.ERRNO_BADF, nwritten: 0};
        const e = this.file.handle.write(t, {at: Number(this.position)});
        return (
          (this.position += BigInt(e)),
          {ret: s.ERRNO_SUCCESS, nwritten: e}
        );
      }
      fd_sync() {
        return (this.file.handle.flush(), s.ERRNO_SUCCESS);
      }
      constructor(t) {
        (super(),
          (this.position = 0n),
          (this.file = t),
          (this.ino = R.issue_ino()));
      }
    }
    function h(t, e) {
      return new Proxy(t, {
        get(t, r, n) {
          const s = Reflect.get(t, r, n);
          return e.includes(r)
            ? s
            : function (...t) {
                console.log(r, '(', ...t, ')');
                const e = Reflect.apply(s, n, t);
                return (console.log(' =', e), e);
              };
        },
      });
    }
    return n;
  })(),
);
