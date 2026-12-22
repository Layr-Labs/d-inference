### Qwen4's output head keeps the right word in every case

- When Qwen4-35B-A3B checks three drafted words in one step, a quick check first leaves out words that can't win. It didn't count one rounding, so with specially constructed inputs it could leave out the right word. Now it counts it. No real answer is known to have been affected: Darkbloom drafts at most two words at a time, and the check isn't used then. The flaw and its fix were found by iwantaname21 in the public mlx.fast project.
