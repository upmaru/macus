defmodule Macus.Store.SetupRuns do
  @moduledoc """
  Imports setup runs from `STATE/setup/progress.jsonl` at server start
  (`Macus.Store.Boot`).

  The file is owned by the setup that writes it and is only read here. It
  must be a regular file of the owner that nobody else can write, at most
  1 MiB; otherwise nothing is imported. Each line is a JSON object

      {"run": "<run id>", "at": "<ISO 8601 time>", "step": "<step>", "status": "<status>"}

  and a run's lines appear in order. A run whose last line has status
  `ready` is imported as `ready`, one whose last line has status `failed` as
  `failed`. A run without a final line is imported as `interrupted` once a
  later run has started; the newest run may still be running and is left
  for a later start. Lines that are not such objects are skipped. Each run
  is imported once, with its creation event `import` by `system:macus`, and
  has no transitions afterwards.

  This line format is provisional until the first-run onboarding change
  defines the writer.
  """

  import Bitwise

  alias Macus.{Configuration, PrivatePath, Repo}
  alias Macus.Store.{Actor, Governed, SetupRun}

  @max_bytes 1_048_576

  @doc "The progress file of the selected state."
  @spec path(Configuration.t()) :: String.t()
  def path(%Configuration{state_dir: dir}), do: Path.join([dir, "setup", "progress.jsonl"])

  @doc """
  Imports the finished runs of the state's progress file that are not
  stored yet. Returns how many were imported.
  """
  @spec import(Configuration.t(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def import(%Configuration{} = state, uid) do
    case read(path(state), uid) do
      {:ok, lines} -> lines |> runs() |> store()
      :skip -> {:ok, 0}
    end
  end

  defp read(path, uid) do
    real = PrivatePath.system_alias(path)

    with {:ok, %File.Stat{type: :regular, uid: ^uid, mode: mode, size: size}}
         when band(mode, 0o022) == 0 and size <= @max_bytes <- File.lstat(real),
         {:ok, bytes} <- File.read(real) do
      {:ok, bytes |> String.split("\n", trim: true) |> Enum.flat_map(&line/1)}
    else
      _ -> :skip
    end
  end

  defp line(text) do
    with {:ok, %{"run" => run, "at" => at, "status" => status} = entry}
         when is_binary(run) and byte_size(run) in 1..128 and is_binary(at) and
                is_binary(status) <-
           Jason.decode(text),
         {:ok, at, 0} <- DateTime.from_iso8601(at) do
      step = entry["step"]
      [%{run: run, at: DateTime.truncate(at, :second), status: status, step: step(step)}]
    else
      _ -> []
    end
  end

  defp step(step) when is_binary(step) and byte_size(step) <= 128, do: step
  defp step(_step), do: nil

  # Runs in order of first appearance, each with its outcome.
  defp runs(lines) do
    order = lines |> Enum.map(& &1.run) |> Enum.uniq()
    grouped = Enum.group_by(lines, & &1.run)
    newest = List.last(order)

    Enum.flat_map(order, fn run ->
      entries = grouped[run]
      last = List.last(entries)

      state =
        case last.status do
          "ready" -> "ready"
          "failed" -> "failed"
          _ when run == newest -> nil
          _ -> "interrupted"
        end

      if state do
        [
          %{
            run_id: run,
            started_at: hd(entries).at,
            finished_at: if(state == "interrupted", do: nil, else: last.at),
            last_step: last.step,
            current_state: state
          }
        ]
      else
        []
      end
    end)
  end

  defp store(runs) do
    Repo.transaction(fn ->
      system = Actor.system() || Repo.rollback(:no_system_actor)

      Enum.count(runs, fn attrs ->
        if Repo.get_by(SetupRun, run_id: attrs.run_id) do
          false
        else
          with {:ok, run} <- attrs |> SetupRun.changeset() |> Repo.insert(),
               {:ok, _event} <- Governed.created(SetupRun.Event, run, system, "import") do
            true
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end
      end)
    end)
  end
end
