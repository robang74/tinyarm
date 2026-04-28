!(function (_, R) {
  if ('object' === typeof exports && 'object' === typeof module)
    module.exports = R();
  else if ('function' === typeof define && define.amd) define([], R);
  else {
    const t = R();
    for (const E in t) ('object' === typeof exports ? exports : _)[E] = t[E];
  }
})(self, () =>
  (() => {
    'use strict';
    var _ = {
        d: (R, t) => {
          for (const E in t)
            _.o(t, E) &&
              !_.o(R, E) &&
              Object.defineProperty(R, E, {enumerable: !0, get: t[E]});
        },
        o: (_, R) => Object.prototype.hasOwnProperty.call(_, R),
        r: _ => {
          ('undefined' !== typeof Symbol &&
            Symbol.toStringTag &&
            Object.defineProperty(_, Symbol.toStringTag, {value: 'Module'}),
            Object.defineProperty(_, '__esModule', {value: !0}));
        },
      },
      R = {};
    (_.r(R),
      _.d(R, {
        ADVICE_DONTNEED: () => cR,
        ADVICE_NOREUSE: () => HR,
        ADVICE_NORMAL: () => oR,
        ADVICE_RANDOM: () => hR,
        ADVICE_SEQUENTIAL: () => aR,
        ADVICE_WILLNEED: () => UR,
        CLOCKID_MONOTONIC: () => O,
        CLOCKID_PROCESS_CPUTIME_ID: () => T,
        CLOCKID_REALTIME: () => e,
        CLOCKID_THREAD_CPUTIME_ID: () => S,
        Ciovec: () => SR,
        Dirent: () => PR,
        ERRNO_2BIG: () => i,
        ERRNO_ACCES: () => I,
        ERRNO_ADDRINUSE: () => A,
        ERRNO_ADDRNOTAVAIL: () => n,
        ERRNO_AFNOSUPPORT: () => L,
        ERRNO_AGAIN: () => r,
        ERRNO_ALREADY: () => D,
        ERRNO_BADF: () => G,
        ERRNO_BADMSG: () => C,
        ERRNO_BUSY: () => F,
        ERRNO_CANCELED: () => P,
        ERRNO_CHILD: () => o,
        ERRNO_CONNABORTED: () => a,
        ERRNO_CONNREFUSED: () => h,
        ERRNO_CONNRESET: () => U,
        ERRNO_DEADLK: () => c,
        ERRNO_DESTADDRREQ: () => H,
        ERRNO_DOM: () => d,
        ERRNO_DQUOT: () => g,
        ERRNO_EXIST: () => l,
        ERRNO_FAULT: () => y,
        ERRNO_FBIG: () => M,
        ERRNO_HOSTUNREACH: () => f,
        ERRNO_IDRM: () => b,
        ERRNO_ILSEQ: () => u,
        ERRNO_INPROGRESS: () => B,
        ERRNO_INTR: () => Y,
        ERRNO_INVAL: () => p,
        ERRNO_IO: () => m,
        ERRNO_ISCONN: () => K,
        ERRNO_ISDIR: () => V,
        ERRNO_LOOP: () => W,
        ERRNO_MFILE: () => w,
        ERRNO_MLINK: () => v,
        ERRNO_MSGSIZE: () => x,
        ERRNO_MULTIHOP: () => X,
        ERRNO_NAMETOOLONG: () => j,
        ERRNO_NETDOWN: () => Q,
        ERRNO_NETRESET: () => Z,
        ERRNO_NETUNREACH: () => k,
        ERRNO_NFILE: () => z,
        ERRNO_NOBUFS: () => q,
        ERRNO_NODEV: () => J,
        ERRNO_NOENT: () => $,
        ERRNO_NOEXEC: () => __,
        ERRNO_NOLCK: () => R_,
        ERRNO_NOLINK: () => t_,
        ERRNO_NOMEM: () => E_,
        ERRNO_NOMSG: () => N_,
        ERRNO_NOPROTOOPT: () => e_,
        ERRNO_NOSPC: () => O_,
        ERRNO_NOSYS: () => T_,
        ERRNO_NOTCAPABLE: () => M_,
        ERRNO_NOTCONN: () => S_,
        ERRNO_NOTDIR: () => s_,
        ERRNO_NOTEMPTY: () => i_,
        ERRNO_NOTRECOVERABLE: () => I_,
        ERRNO_NOTSOCK: () => A_,
        ERRNO_NOTSUP: () => n_,
        ERRNO_NOTTY: () => L_,
        ERRNO_NXIO: () => r_,
        ERRNO_OVERFLOW: () => D_,
        ERRNO_OWNERDEAD: () => G_,
        ERRNO_PERM: () => C_,
        ERRNO_PIPE: () => F_,
        ERRNO_PROTO: () => P_,
        ERRNO_PROTONOSUPPORT: () => o_,
        ERRNO_PROTOTYPE: () => a_,
        ERRNO_RANGE: () => h_,
        ERRNO_ROFS: () => U_,
        ERRNO_SPIPE: () => c_,
        ERRNO_SRCH: () => H_,
        ERRNO_STALE: () => d_,
        ERRNO_SUCCESS: () => s,
        ERRNO_TIMEDOUT: () => g_,
        ERRNO_TXTBSY: () => l_,
        ERRNO_XDEV: () => y_,
        EVENTRWFLAGS_FD_READWRITE_HANGUP: () => XR,
        EVENTTYPE_CLOCK: () => wR,
        EVENTTYPE_FD_READ: () => vR,
        EVENTTYPE_FD_WRITE: () => xR,
        Event: () => ZR,
        FDFLAGS_APPEND: () => dR,
        FDFLAGS_DSYNC: () => gR,
        FDFLAGS_NONBLOCK: () => lR,
        FDFLAGS_RSYNC: () => yR,
        FDFLAGS_SYNC: () => MR,
        FD_STDERR: () => N,
        FD_STDIN: () => t,
        FD_STDOUT: () => E,
        FILETYPE_BLOCK_DEVICE: () => nR,
        FILETYPE_CHARACTER_DEVICE: () => LR,
        FILETYPE_DIRECTORY: () => rR,
        FILETYPE_REGULAR_FILE: () => DR,
        FILETYPE_SOCKET_DGRAM: () => GR,
        FILETYPE_SOCKET_STREAM: () => CR,
        FILETYPE_SYMBOLIC_LINK: () => FR,
        FILETYPE_UNKNOWN: () => AR,
        FSTFLAGS_ATIM: () => bR,
        FSTFLAGS_ATIM_NOW: () => uR,
        FSTFLAGS_MTIM: () => BR,
        FSTFLAGS_MTIM_NOW: () => YR,
        Fdstat: () => fR,
        Filestat: () => WR,
        Iovec: () => TR,
        OFLAGS_CREAT: () => pR,
        OFLAGS_DIRECTORY: () => mR,
        OFLAGS_EXCL: () => KR,
        OFLAGS_TRUNC: () => VR,
        PREOPENTYPE_DIR: () => Mt,
        Prestat: () => bt,
        PrestatDir: () => ft,
        RIFLAGS_RECV_PEEK: () => Ht,
        RIFLAGS_RECV_WAITALL: () => dt,
        RIGHTS_FD_ADVISE: () => K_,
        RIGHTS_FD_ALLOCATE: () => V_,
        RIGHTS_FD_DATASYNC: () => f_,
        RIGHTS_FD_FDSTAT_SET_FLAGS: () => B_,
        RIGHTS_FD_FILESTAT_GET: () => $_,
        RIGHTS_FD_FILESTAT_SET_SIZE: () => _R,
        RIGHTS_FD_FILESTAT_SET_TIMES: () => RR,
        RIGHTS_FD_READ: () => b_,
        RIGHTS_FD_READDIR: () => j_,
        RIGHTS_FD_SEEK: () => u_,
        RIGHTS_FD_SYNC: () => Y_,
        RIGHTS_FD_TELL: () => p_,
        RIGHTS_FD_WRITE: () => m_,
        RIGHTS_PATH_CREATE_DIRECTORY: () => W_,
        RIGHTS_PATH_CREATE_FILE: () => w_,
        RIGHTS_PATH_FILESTAT_GET: () => z_,
        RIGHTS_PATH_FILESTAT_SET_SIZE: () => q_,
        RIGHTS_PATH_FILESTAT_SET_TIMES: () => J_,
        RIGHTS_PATH_LINK_SOURCE: () => v_,
        RIGHTS_PATH_LINK_TARGET: () => x_,
        RIGHTS_PATH_OPEN: () => X_,
        RIGHTS_PATH_READLINK: () => Q_,
        RIGHTS_PATH_REMOVE_DIRECTORY: () => ER,
        RIGHTS_PATH_RENAME_SOURCE: () => Z_,
        RIGHTS_PATH_RENAME_TARGET: () => k_,
        RIGHTS_PATH_SYMLINK: () => tR,
        RIGHTS_PATH_UNLINK_FILE: () => NR,
        RIGHTS_POLL_FD_READWRITE: () => eR,
        RIGHTS_SOCK_SHUTDOWN: () => OR,
        ROFLAGS_RECV_DATA_TRUNCATED: () => gt,
        SDFLAGS_RD: () => lt,
        SDFLAGS_WR: () => yt,
        SIGNAL_ABRT: () => Rt,
        SIGNAL_ALRM: () => st,
        SIGNAL_BUS: () => tt,
        SIGNAL_CHLD: () => It,
        SIGNAL_CONT: () => At,
        SIGNAL_FPE: () => Et,
        SIGNAL_HUP: () => zR,
        SIGNAL_ILL: () => $R,
        SIGNAL_INT: () => qR,
        SIGNAL_KILL: () => Nt,
        SIGNAL_NONE: () => kR,
        SIGNAL_PIPE: () => St,
        SIGNAL_POLL: () => ht,
        SIGNAL_PROF: () => ot,
        SIGNAL_PWR: () => Ut,
        SIGNAL_QUIT: () => JR,
        SIGNAL_SEGV: () => Ot,
        SIGNAL_STOP: () => nt,
        SIGNAL_SYS: () => ct,
        SIGNAL_TERM: () => it,
        SIGNAL_TRAP: () => _t,
        SIGNAL_TSTP: () => Lt,
        SIGNAL_TTIN: () => rt,
        SIGNAL_TTOU: () => Dt,
        SIGNAL_URG: () => Gt,
        SIGNAL_USR1: () => et,
        SIGNAL_USR2: () => Tt,
        SIGNAL_VTALRM: () => Pt,
        SIGNAL_WINCH: () => at,
        SIGNAL_XCPU: () => Ct,
        SIGNAL_XFSZ: () => Ft,
        SUBCLOCKFLAGS_SUBSCRIPTION_CLOCK_ABSTIME: () => jR,
        Subscription: () => QR,
        WHENCE_CUR: () => iR,
        WHENCE_END: () => IR,
        WHENCE_SET: () => sR,
      }));
    const t = 0,
      E = 1,
      N = 2,
      e = 0,
      O = 1,
      T = 2,
      S = 3,
      s = 0,
      i = 1,
      I = 2,
      A = 3,
      n = 4,
      L = 5,
      r = 6,
      D = 7,
      G = 8,
      C = 9,
      F = 10,
      P = 11,
      o = 12,
      a = 13,
      h = 14,
      U = 15,
      c = 16,
      H = 17,
      d = 18,
      g = 19,
      l = 20,
      y = 21,
      M = 22,
      f = 23,
      b = 24,
      u = 25,
      B = 26,
      Y = 27,
      p = 28,
      m = 29,
      K = 30,
      V = 31,
      W = 32,
      w = 33,
      v = 34,
      x = 35,
      X = 36,
      j = 37,
      Q = 38,
      Z = 39,
      k = 40,
      z = 41,
      q = 42,
      J = 43,
      $ = 44,
      __ = 45,
      R_ = 46,
      t_ = 47,
      E_ = 48,
      N_ = 49,
      e_ = 50,
      O_ = 51,
      T_ = 52,
      S_ = 53,
      s_ = 54,
      i_ = 55,
      I_ = 56,
      A_ = 57,
      n_ = 58,
      L_ = 59,
      r_ = 60,
      D_ = 61,
      G_ = 62,
      C_ = 63,
      F_ = 64,
      P_ = 65,
      o_ = 66,
      a_ = 67,
      h_ = 68,
      U_ = 69,
      c_ = 70,
      H_ = 71,
      d_ = 72,
      g_ = 73,
      l_ = 74,
      y_ = 75,
      M_ = 76,
      f_ = 1,
      b_ = 2,
      u_ = 4,
      B_ = 8,
      Y_ = 16,
      p_ = 32,
      m_ = 64,
      K_ = 128,
      V_ = 256,
      W_ = 512,
      w_ = 1024,
      v_ = 2048,
      x_ = 4096,
      X_ = 8192,
      j_ = 16384,
      Q_ = 32768,
      Z_ = 65536,
      k_ = 1 << 17,
      z_ = 1 << 18,
      q_ = 1 << 19,
      J_ = 1 << 20,
      $_ = 1 << 21,
      _R = 1 << 22,
      RR = 1 << 23,
      tR = 1 << 24,
      ER = 1 << 25,
      NR = 1 << 26,
      eR = 1 << 27,
      OR = 1 << 28;
    class TR {
      static read_bytes(_, R) {
        const t = new TR();
        return (
          (t.buf = _.getUint32(R, !0)),
          (t.buf_len = _.getUint32(R + 4, !0)),
          t
        );
      }
      static read_bytes_array(_, R, t) {
        const E = [];
        for (let N = 0; N < t; N++) E.push(TR.read_bytes(_, R + 8 * N));
        return E;
      }
    }
    class SR {
      static read_bytes(_, R) {
        const t = new SR();
        return (
          (t.buf = _.getUint32(R, !0)),
          (t.buf_len = _.getUint32(R + 4, !0)),
          t
        );
      }
      static read_bytes_array(_, R, t) {
        const E = [];
        for (let N = 0; N < t; N++) E.push(SR.read_bytes(_, R + 8 * N));
        return E;
      }
    }
    const sR = 0,
      iR = 1,
      IR = 2,
      AR = 0,
      nR = 1,
      LR = 2,
      rR = 3,
      DR = 4,
      GR = 5,
      CR = 6,
      FR = 7;
    class PR {
      head_length() {
        return 24;
      }
      name_length() {
        return this.dir_name.byteLength;
      }
      write_head_bytes(_, R) {
        (_.setBigUint64(R, this.d_next, !0),
          _.setBigUint64(R + 8, this.d_ino, !0),
          _.setUint32(R + 16, this.dir_name.length, !0),
          _.setUint8(R + 20, this.d_type));
      }
      write_name_bytes(_, R, t) {
        _.set(this.dir_name.slice(0, Math.min(this.dir_name.byteLength, t)), R);
      }
      constructor(_, R, t, E) {
        const N = new TextEncoder().encode(t);
        ((this.d_next = _),
          (this.d_ino = R),
          (this.d_namlen = N.byteLength),
          (this.d_type = E),
          (this.dir_name = N));
      }
    }
    const oR = 0,
      aR = 1,
      hR = 2,
      UR = 3,
      cR = 4,
      HR = 5,
      dR = 1,
      gR = 2,
      lR = 4,
      yR = 8,
      MR = 16;
    class fR {
      write_bytes(_, R) {
        (_.setUint8(R, this.fs_filetype),
          _.setUint16(R + 2, this.fs_flags, !0),
          _.setBigUint64(R + 8, this.fs_rights_base, !0),
          _.setBigUint64(R + 16, this.fs_rights_inherited, !0));
      }
      constructor(_, R) {
        ((this.fs_rights_base = 0n),
          (this.fs_rights_inherited = 0n),
          (this.fs_filetype = _),
          (this.fs_flags = R));
      }
    }
    const bR = 1,
      uR = 2,
      BR = 4,
      YR = 8,
      pR = 1,
      mR = 2,
      KR = 4,
      VR = 8;
    class WR {
      write_bytes(_, R) {
        (_.setBigUint64(R, this.dev, !0),
          _.setBigUint64(R + 8, this.ino, !0),
          _.setUint8(R + 16, this.filetype),
          _.setBigUint64(R + 24, this.nlink, !0),
          _.setBigUint64(R + 32, this.size, !0),
          _.setBigUint64(R + 38, this.atim, !0),
          _.setBigUint64(R + 46, this.mtim, !0),
          _.setBigUint64(R + 52, this.ctim, !0));
      }
      constructor(_, R, t) {
        ((this.dev = 0n),
          (this.nlink = 0n),
          (this.atim = 0n),
          (this.mtim = 0n),
          (this.ctim = 0n),
          (this.ino = _),
          (this.filetype = R),
          (this.size = t));
      }
    }
    const wR = 0,
      vR = 1,
      xR = 2,
      XR = 1,
      jR = 1;
    class QR {
      static read_bytes(_, R) {
        return new QR(
          _.getBigUint64(R, !0),
          _.getUint8(R + 8),
          _.getUint32(R + 16, !0),
          _.getBigUint64(R + 24, !0),
          _.getUint16(R + 36, !0),
        );
      }
      constructor(_, R, t, E, N) {
        ((this.userdata = _),
          (this.eventtype = R),
          (this.clockid = t),
          (this.timeout = E),
          (this.flags = N));
      }
    }
    class ZR {
      write_bytes(_, R) {
        (_.setBigUint64(R, this.userdata, !0),
          _.setUint16(R + 8, this.error, !0),
          _.setUint8(R + 10, this.eventtype));
      }
      constructor(_, R, t) {
        ((this.userdata = _), (this.error = R), (this.eventtype = t));
      }
    }
    const kR = 0,
      zR = 1,
      qR = 2,
      JR = 3,
      $R = 4,
      _t = 5,
      Rt = 6,
      tt = 7,
      Et = 8,
      Nt = 9,
      et = 10,
      Ot = 11,
      Tt = 12,
      St = 13,
      st = 14,
      it = 15,
      It = 16,
      At = 17,
      nt = 18,
      Lt = 19,
      rt = 20,
      Dt = 21,
      Gt = 22,
      Ct = 23,
      Ft = 24,
      Pt = 25,
      ot = 26,
      at = 27,
      ht = 28,
      Ut = 29,
      ct = 30,
      Ht = 1,
      dt = 2,
      gt = 1,
      lt = 1,
      yt = 2,
      Mt = 0;
    class ft {
      write_bytes(_, R) {
        _.setUint32(R, this.pr_name.byteLength, !0);
      }
      constructor(_) {
        this.pr_name = new TextEncoder().encode(_);
      }
    }
    class bt {
      static dir(_) {
        const R = new bt();
        return ((R.tag = Mt), (R.inner = new ft(_)), R);
      }
      write_bytes(_, R) {
        (_.setUint32(R, this.tag, !0), this.inner.write_bytes(_, R + 4));
      }
    }
    return R;
  })(),
);
