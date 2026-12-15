package Slim::Utils::Log; use Exporter 'import'; our @EXPORT=qw(logger); sub logger { bless {}, 'L' }
package L; our $AUTOLOAD; sub AUTOLOAD { 0 } sub DESTROY {} 1;
