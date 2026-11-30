test_that("no deadlock when no stdout + wait", {
  skip("failure would freeze")

  p <- process$new("seq", c("1", "100000"))
  p$wait()
})

test_that("wait with timeout", {
  px <- get_tool("px")
  p <- process$new(px, c("sleep", "3"))
  expect_true(p$is_alive())

  t1 <- proc.time()
  p$wait(timeout = 100)
  t2 <- proc.time()

  expect_true(p$is_alive())
  expect_true((t2 - t1)["elapsed"] > 50 / 1000)
  expect_true((t2 - t1)["elapsed"] < 3000 / 1000)

  p$kill()
  expect_false(p$is_alive())
})

test_that("wait after process already exited", {
  px <- get_tool("px")

  pxs <- replicate(20, process$new(px, c("outln", "foo", "outln", "bar")))
  rm(pxs)

  p <- process$new(
    px,
    c("outln", "foo", "outln", "bar", "outln", "foobar")
  )
  on.exit(p$kill(), add = TRUE)

  ## Make sure it is done
  p$wait()

  ## Now wait() should return immediately, regardless of timeout
  expect_true(system.time(p$wait())[["elapsed"]] < 1)
  expect_true(system.time(p$wait(3000))[["elapsed"]] < 1)
})

test_that("no fd leak on unix", {
  skip_on_cran()
  skip_on_os("solaris")
  if (is_windows()) {
    return(expect_true(TRUE))
  }
  skip_on_covr()

  # We run this test in a subprocess, so we can send an interrupt to it
  # We start a subprocess (within the subprocess) and wait on it.
  # Then the main process, after waiting a second so that everything is
  # set up in the subprocess, sends an interrupt. The suprocess catches
  # this interrupts and copies everything back to the main process.

  rs <- callr::r_session$new()
  on.exit(rs$close(), add = TRUE)

  rs$call(function() {
    fd1 <- ps::ps_num_fds(ps::ps_handle())
    p <- processx::process$new("sleep", "3", poll_connection = FALSE)
    err <- tryCatch(ret <- p$wait(), interrupt = function(e) e)
    fd2 <- ps::ps_num_fds(ps::ps_handle())
    list(fd1 = fd1, fd2 = fd2, err = err)
  })

  Sys.sleep(1)
  rs$interrupt()
  rs$poll_io(1000)
  res <- rs$read()

  expect_equal(res$result$fd1, res$result$fd2)
  expect_s3_class(res$result$err, "interrupt")
})

test_that("interrupted wait() does not close newly opened file descriptors", {
  skip_on_os("windows")
  skip_on_cran()
  skip_if_not_installed("callr")
  skip_if(is_valgrind())
  skip_if(is_san())

  rs <- callr::r_session$new()
  withr::defer(rs$close())

  ready <- withr::local_tempfile()
  rs$call(
    function(px_tool, ready) {
      p <- processx::process$new(
        px_tool,
        c("sleep", "60"),
        poll_connection = FALSE
      )
      on.exit(try(p$kill(), silent = TRUE), add = TRUE)
      pid <- p$get_pid()

      f1 <- tempfile()
      f2 <- tempfile()
      on.exit(unlink(c(f1, f2)), add = TRUE)
      gc()

      file.create(ready)
      err <- tryCatch(p$wait(), interrupt = function(e) e)

      c1 <- processx::conn_create_file(f1, read = FALSE, write = TRUE)
      c2 <- processx::conn_create_file(f2, read = FALSE, write = TRUE)
      on.exit(close(c1), add = TRUE)
      on.exit(close(c2), add = TRUE)

      tools::pskill(pid, tools::SIGKILL)
      # process__exists() uses kill(pid, 0) without reaping zombies, so it
      # becomes FALSE only after SIGCHLD itself has reaped the child.
      deadline <- Sys.time() + 5
      while (processx:::process__exists(pid) && Sys.time() < deadline) {
        Sys.sleep(0.05)
      }

      list(
        err = err,
        reaped = !processx:::process__exists(pid),
        w1 = processx::conn_write(c1, "ok"),
        w2 = processx::conn_write(c2, "ok")
      )
    },
    list(px_tool = get_tool("px"), ready = ready)
  )

  retry_until(function() file.exists(ready), interrupt = 0.02, timeout = 10)
  Sys.sleep(0.1)
  rs$interrupt()

  deadline <- Sys.time() + 10
  res <- NULL
  while (is.null(res) && Sys.time() < deadline) {
    if (rs$poll_process(500) == "ready") {
      msg <- rs$read()
      if (!is.null(msg) && msg$code != 301L) {
        res <- msg
      }
    }
  }

  expect_false(is.null(res))
  expect_null(res$error)
  expect_s3_class(res$result$err, "interrupt")
  expect_true(res$result$reaped)
  expect_equal(res$result$w1, raw())
  expect_equal(res$result$w2, raw())
})

test_that("interrupted kill() with grace restores signal handling", {
  skip_on_os("windows")
  skip_on_cran()
  skip_if_not_installed("callr")
  skip_if(is_valgrind())
  skip_if(is_san())

  rs <- callr::r_session$new()
  withr::defer(rs$close())

  ready <- withr::local_tempfile()
  rs$call(
    function(px_tool, ready) {
      p <- processx::process$new(
        px_tool,
        c("sigterm", "ignore", "outln", "ready", "sleep", "60"),
        stdout = "|",
        poll_connection = FALSE
      )
      on.exit(try(p$kill(), silent = TRUE), add = TRUE)
      pid <- p$get_pid()

      deadline <- Sys.time() + 5
      out <- character()
      while (!("ready" %in% out) && Sys.time() < deadline) {
        p$poll_io(500)
        out <- c(out, p$read_output_lines())
      }

      file.create(ready)
      err <- tryCatch(p$kill(grace = 60), interrupt = function(e) e)

      tools::pskill(pid, tools::SIGKILL)
      # process__exists() uses kill(pid, 0) without reaping zombies, so it
      # becomes FALSE only if SIGCHLD is unblocked and reaped the child.
      deadline <- Sys.time() + 5
      while (processx:::process__exists(pid) && Sys.time() < deadline) {
        Sys.sleep(0.05)
      }

      list(
        ready = "ready" %in% out,
        err = err,
        reaped = !processx:::process__exists(pid)
      )
    },
    list(px_tool = get_tool("px"), ready = ready)
  )

  retry_until(function() file.exists(ready), interrupt = 0.02, timeout = 10)
  Sys.sleep(0.1)
  rs$interrupt()

  deadline <- Sys.time() + 10
  res <- NULL
  while (is.null(res) && Sys.time() < deadline) {
    if (rs$poll_process(500) == "ready") {
      msg <- rs$read()
      if (!is.null(msg) && msg$code != 301L) {
        res <- msg
      }
    }
  }

  expect_false(is.null(res))
  expect_null(res$error)
  expect_true(res$result$ready)
  expect_s3_class(res$result$err, "interrupt")
  expect_true(res$result$reaped)
})
