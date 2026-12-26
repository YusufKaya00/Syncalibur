<html>
<body>Don't (stop
<?php if ($a): ?>
  <b><?= htmlspecialchars("it's {$a['b']} (") ?></b>
<?php endif;
$x = <<<EOT
  it's (raw "text"
EOT;
$y = <<<'EOT'
  $no {interpolation
EOT;
// don't ?>
<p>:)</p>
