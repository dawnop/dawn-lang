cuda_tile.module @m {
  entry @ce_reduce_mean(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<i32>>, %arg2: tile<ptr<f32>>, %arg3: tile<i32>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 1> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: 0.0> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6, %7 = for %8 in (%1 to %2, step %3) : tile<i32> iter_values(%9 = %4, %10 = %5) -> (tile<f32>, tile<f32>) {
      %11 = assume div_by<16>, %arg0 : tile<ptr<f32>>
      %12 = make_tensor_view %11, shape = [128], strides = [1] : tensor_view<128xf32, strides=[1]>
      %13 = make_partition_view %12 : partition_view<tile=(1024), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>
      %14, %15 = load_view_tko weak %13[%8] token=%0 : partition_view<tile=(1024), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> tile<1024xf32>, token
      %16 = assume div_by<16>, %arg1 : tile<ptr<i32>>
      %17 = make_tensor_view %16, shape = [128], strides = [1] : tensor_view<128xi32, strides=[1]>
      %18 = make_partition_view %17 : partition_view<tile=(1024), padding_value = zero, tensor_view<128xi32, strides=[1]>, dim_map=[0]>
      %19, %20 = load_view_tko weak %18[%8] token=%0 : partition_view<tile=(1024), padding_value = zero, tensor_view<128xi32, strides=[1]>, dim_map=[0]>, tile<i32> -> tile<1024xi32>, token
      %21 = constant <i32: 1024> : tile<i32>
      %22 = muli %8, %21 : tile<i32>
      %23 = reshape %22 : tile<i32> -> tile<1xi32>
      %24 = broadcast %23 : tile<1xi32> -> tile<1024xi32>
      %25 = iota : tile<1024xi32>
      %26 = addi %24, %25 : tile<1024xi32>
      %27 = constant <i32: 128> : tile<1024xi32>
      %28 = cmpi less_than %26, %27, signed : tile<1024xi32> -> tile<1024xi1>
      %29 = reshape %arg3 : tile<i32> -> tile<1xi32>
      %30 = broadcast %29 : tile<1xi32> -> tile<1024xi32>
      %31 = cmpi not_equal %19, %30, signed : tile<1024xi32> -> tile<1024xi1>
      %32 = constant <i1: 0> : tile<1024xi1>
      %33 = select %28, %31, %32 : tile<1024xi1>, tile<1024xi1>
      %34 = constant <f32: 0.0> : tile<1024xf32>
      %35 = select %33, %14, %34 : tile<1024xi1>, tile<1024xf32>
      %36 = constant <f32: 1.0> : tile<1024xf32>
      %37 = constant <f32: 0.0> : tile<1024xf32>
      %38 = select %33, %36, %37 : tile<1024xi1>, tile<1024xf32>
      %39 = reduce %35 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%40: tile<f32>, %41: tile<f32>) {
        %42 = addf %40, %41 rounding<nearest_even> : tile<f32>
        yield %42 : tile<f32>
      }
      %43 = addf %9, %39 rounding<nearest_even> : tile<f32>
      %44 = reduce %38 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%45: tile<f32>, %46: tile<f32>) {
        %47 = addf %45, %46 rounding<nearest_even> : tile<f32>
        yield %47 : tile<f32>
      }
      %48 = addf %10, %44 rounding<nearest_even> : tile<f32>
      continue %43, %48 : tile<f32>, tile<f32>
    }
    %49 = divf %6, %7 rounding<nearest_even> : tile<f32>
    %50 = reshape %49 : tile<f32> -> tile<1xf32>
    %51 = broadcast %50 : tile<1xf32> -> tile<1xf32>
    %52 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %53 = make_tensor_view %52, shape = [1], strides = [1] : tensor_view<1xf32, strides=[1]>
    %54 = make_partition_view %53 : partition_view<tile=(1), padding_value = zero, tensor_view<1xf32, strides=[1]>, dim_map=[0]>
    %55, %56, %57 = get_tile_block_id : tile<i32>
    %58 = store_view_tko weak %51, %54[%55] token=%0 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<1xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
    return
  }
}
